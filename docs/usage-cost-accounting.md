# Usage and cost accounting

Statistics shows API-equivalent estimates in USD. Codex uses the app's local
rollouts, including archived Zstandard files, grouped by request timestamp in
the local calendar. The estimate splits cached input from fresh input and
charges reasoning within reported output. Long-context prices use the full
request input size, including cache hits. Auto Review uses the GPT-5.5 estimate.
[OpenAI pricing](https://developers.openai.com/api/docs/pricing)
[Tokei accounting reference](https://github.com/cclank/tokei/blob/main/CALCULATION.md)

New response records identify requests by response ID. Legacy token-count
records are deduplicated against those records and repeated cumulative counters.
The dashboard replaces observed quota-snapshot deltas for sessions covered by
the local history so they do not count twice. The v3 ledger migration discards
legacy Codex amounts that combined ordinary and cached input and preserves other
usage counters and activity data.

Antigravity has its own daily, calendar-week and calendar-month estimates,
derived from its local conversation databases. Models without a known price are
included in token totals and excluded from the estimate. The stats collector
does not read Tokei's caches or require its app.
[Gemini API pricing](https://ai.google.dev/gemini-api/docs/pricing)

Keep timeline history separate from remaining subscription quota. Compressed
rollouts use the bundled [Zstandard library](https://github.com/meta/zstd).
