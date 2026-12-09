# Observability SOP

## Logging Taxonomy

- Add new `LogCategory` entries only when existing domains don't cover a scenario
- Redact filesystem details with `LogPrivacy.filename(_:)`
- Clamp long metadata via `LogPrivacy.truncated(_:limit:)` before logging

## Metrics

- Wrap optional counters with `Metrics.increment` only after calling `Metrics.enable(true)`
- Enable in debug builds or test harnesses only
- Leave metrics disabled in production builds unless explicitly requested

## Observability Checklist

1. Wrap optional counters with `Metrics.increment` only after calling `Metrics.enable(true)` (e.g., in debug builds or test harnesses).
2. Do not publish raw logs or private operational records.
