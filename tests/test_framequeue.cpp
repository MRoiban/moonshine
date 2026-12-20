// macOS standalone regression test, run from the project root:
// clang++ -std=c++17 -fsanitize=address,undefined -Iapp -Ilibs/mac/include \
//   -Ilibs/mac/include/SDL2 -Imoonlight-common-c/moonlight-common-c/src \
//   tests/test_framequeue.cpp app/streaming/video/ffmpeg-renderers/framepacing/framequeue.cpp \
//   build/sync/moonlight-common-c/libmoonlight-common-c.a -Llibs/mac/lib \
//   -lSDL2 -lavcodec.63 -lavutil.61 -lssl.3 -lcrypto.3 -o /tmp/test_framequeue && \
//   DYLD_LIBRARY_PATH="$PWD/libs/mac/lib" /tmp/test_framequeue
#include "streaming/video/ffmpeg-renderers/framepacing/framequeue.h"

#include <cassert>
#include <cstdio>
#include <thread>

static AVFrame* makeFrame(int pts, AVBufferRef* surface)
{
    auto* frame = av_frame_alloc();
    assert(frame);
    frame->pts = pts;
    frame->buf[0] = av_buffer_ref(surface);
    assert(frame->buf[0]);
    return frame;
}

int main()
{
    auto& queue = FrameQueue::instance();
    AVBufferRef* surface = av_buffer_alloc(1);
    assert(surface);
    queue.start();
    assert(queue.enqueue(nullptr, true) == 0);

    // In the default policy, preserve FIFO and alternate at the high water mark.
    queue.setHighWaterMark(3);
    for (int i = 1; i <= 5; ++i) {
        assert(queue.enqueue(makeFrame(i, surface)) == (i > 3));
    }
    for (int expected : {2, 3, 5}) {
        auto* next = queue.dequeue();
        assert(next && next->pts == expected);
        av_frame_free(&next);
    }

    // Switch with a full, wrapped ring, then replace pending frames while
    // the renderer still holds a previous frame. Include a decoded IDR.
    queue.setHighWaterMark(5);
    assert(queue.enqueue(makeFrame(6, surface)) == 0);
    auto* current = queue.dequeue();
    for (int i = 7; i <= 11; ++i) {
        auto* next = makeFrame(i, surface);
        if (i == 9) next->pict_type = AV_PICTURE_TYPE_I;
        assert(queue.enqueue(next) == 0);
    }
    for (int i = 12; i <= 100; ++i) {
        assert(queue.enqueue(makeFrame(i, surface), true) == (i == 12 ? 5 : 1));
        assert(queue.count() == 1 && av_buffer_get_ref_count(surface) == 3);
    }
    auto* newest = queue.dequeue();
    assert(current->pts == 6 && newest->pts == 100 && !queue.dequeue());
    av_frame_free(&current);
    av_frame_free(&newest);

    // Race a slow consumer against a producer. Every decoded frame must be
    // delivered once or counted as superseded, including the final burst.
    constexpr int frames = 10000;
    int skipped = 0;
    std::thread producer([&] {
        for (int i = 1; i <= frames; ++i) {
            skipped += queue.enqueue(makeFrame(i, surface), true);
        }
    });
    int rendered = 0;
    int last = 0;
    while (last < frames) {
        queue.waitForEnqueue(1, 2000);
        auto* frame = queue.dequeue();
        assert(frame && frame->pts > last);
        last = static_cast<int>(frame->pts);
        ++rendered;
        av_frame_free(&frame);
    }
    producer.join();
    assert(rendered + skipped == frames);
    queue.stop();
    queue.enqueue(makeFrame(101, surface), true);
    assert(queue.isEmpty() && av_buffer_get_ref_count(surface) == 1);
    av_buffer_unref(&surface);
    puts("PASS frame queue ordering, replacement, ownership, accounting and shutdown");
}
