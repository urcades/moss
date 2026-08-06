# Codex App-Server Startup Measurement

Status: accepted optimization decision for 0.11.0 (7).

Measured on 2026-08-06 with the installed ChatGPT Codex CLI
`0.147.0-alpha.1.2`. Eleven fresh `codex app-server --listen stdio://`
processes were timed from launch through the initialize response. The first
cold sample was 180.11 ms; the ten warm samples were 33.19–36.49 ms, and the
overall median was 34.76 ms.

For comparison, 60 completed bridge turns lasting no more than two minutes
had a median duration of 28.835 seconds. Process initialization was therefore
about 0.12 percent of median short-turn latency, well below the program's
10 percent threshold.

Decision: retain one-shot process isolation. Do not add a connection pool.
`codex.reuseAppServerConnections` is accepted as an optional configuration
key and defaults to `false`; 0.11.0 rejects `true` with an actionable
validation error rather than silently ignoring it. A future release may
implement a pool of at most three sequential
connections only after a new measurement crosses the threshold and adds an
independent rollback gate.

The measurement used aggregate timestamps only. No prompt, response, sender,
or attachment content was captured.
