# Contributing to `SparkRay.jl`

Thank you for your interest in improving the official SparkRay Julia SDK.

## Getting Started

```bash
julia --project=. -e 'using Pkg; Pkg.test()'
```

## Guidelines

- Keep runtime dependencies minimal (`HTTP`, `JSON3`, and standard library `UUIDs`).
- Keep all USD spend-cap comparisons exact using `BigInt` nano-dollars (`parse_nano_usd`, `evaluate_quote`).
- Add offline loopback HTTP unit tests in `test/runtests.jl` for every behavioral change.

## Security

Report security issues privately per [SECURITY.md](SECURITY.md).
