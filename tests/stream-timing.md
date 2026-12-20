# Stream timing checks

Run from the repository root on macOS after a release build in `build/sync`.

```sh
clang++ -std=c++17 -Wall -Wextra -fsanitize=address,undefined \
  tests/test_stream_timing.cpp -o /tmp/moon-timing
/tmp/moon-timing

clang -O2 -Wall -Wextra -Imoonlight-common-c/moonlight-common-c/src \
  -Ilibs/mac/include/SDL2 tests/bench_decoder_wait.c \
  build/sync/moonlight-common-c/libmoonlight-common-c.a \
  -Llibs/mac/lib -lSDL2 -lssl.3 -lcrypto.3 -o /tmp/moon-wait
DYLD_LIBRARY_PATH="$PWD/libs/mac/lib" /tmp/moon-wait
```

The timing test covers stable, growing and shrinking delay, timestamp wrap,
clock discontinuities, missing frames, and audio recovery with a bounded backlog.
The benchmark feeds paired queues at roughly 100 FPS and measures the time
from enqueue to consumer wake. It exercises the wait used when FFmpeg requests
additional input. It excludes decoding, presentation and network time.

For a live comparison, hold host frame rate, resolution, codec and display
settings fixed. Compare the same scene with graphs off and on. Check the
session log for the negotiated refresh rate, CoreAudio pre-open result,
decoder input request count and incoming versus rendered frame rates.
A zero additional input request count means the fallback wait had no
effect on that session.
