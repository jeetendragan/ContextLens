import os

/// Public (unredacted) log lines, so `log stream --predicate 'subsystem == "com.jeet.ContextLens"'` shows them.
let lensLog = Logger(subsystem: "com.jeet.ContextLens", category: "lens")
