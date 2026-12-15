# Page devtools spike (not part of the app)

Headless measurements behind the page-devtools verdicts. Run from the repository's top folder:

    python3 Tools/PageDevToolsSpike/server.py 41010 &      # test pages, 127.0.0.1 only
    swiftc -O -swift-version 5 -o /tmp/bench Tools/PageDevToolsSpike/Bench.swift
    /tmp/bench bench 41010 15             # page load and fetch-heavy, 5 configurations, interleaved
    BENCH_HEAVY=1 /tmp/bench bench 41010 25   # 1500 fetch + 500 XHR, and 5000 console.log
    /tmp/bench probe 41010                # what this WebKit offers (responseStatus, entry types, …)
    /tmp/bench input 41010                # synthesized NSEvents: hover, click, pointer drag, keys; visible and parked
    /tmp/bench frames 41010               # requestAnimationFrame rate visible vs parked; Event Timing

The agent capture is read from Sources/AgentPages.swift, so it's what ships. recorder.js is the opt-in network
recorder being measured. The harness's window is transparent and click-through, and the app never activates.
