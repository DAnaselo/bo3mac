# Game thread priority

The game's Main thread hands work to two job workers and the render thread, and waits for the server thread when it hosts a match. At the default priority (31), any of the five can lose its core to another busy app, and the frame waits for it. They now run at a fixed priority of 38, just above user-initiated work and below user interfaces. Audio, network, streaming and shader threads keep their priorities.

A test build switched the five threads between both priorities during hidden Zombies sessions on an M5, so that both saw the same scenes:

| | Default priority | Fixed at 38 |
| --- | ---: | ---: |
| 10 busy user-initiated threads: average FPS | 5 | 69 |
| 10 busy user-initiated threads: median frame | 157 ms | 9.1 ms |
| 10 busy user-initiated threads: longest frame | 805 ms | 465 ms |
| No other load: average frame | 10.07 ms | 9.85 ms |
| No other load: frames of 25 ms or longer | 48 of 5,011 | 41 of 5,178 |

The load is an extreme case, with every core occupied for 36 seconds per column. With no other load the difference is within the noise. That second test ran at nice 5, which lowers both priorities by 5.

Priority 38 comes from a synthetic chain with the same dependencies and load. At 32, 21 of 297 frames took 25 ms or longer. At 38 and at 45 none did. The chain also needs all five threads: without the server thread, 24 of 297 frames were that long, even at 45.

The game logs `[bo3_mac] game threads: fixed priority 38` at start. Set `BO3MAC_GAME_PRIORITY=0` to keep the default priorities. A game started at a nice value above 0 gets a lower priority; zsh does that to commands ended with `&`.
