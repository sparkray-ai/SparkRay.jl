# SparkRay.jl

Official Julia SDK for [SparkRay](https://sparkray.ai) — run image, video, audio, and language models behind one API with direct USD pay-as-you-go metering.

- [Website](https://sparkray.ai) · [Documentation](https://sparkray.ai/docs) · [Models](https://sparkray.ai/models) · [Status](https://status.sparkray.ai)
- Supports Julia 1.10+ with `HTTP.jl`, `JSON3.jl`, and standard library `UUIDs`.
- Exact `BigInt` nano-dollar (`10^-9` USD) spend-cap validation before paid task submission.
- Automatic UUID v4 `Idempotency-Key` headers and `expectedCost` forwarding on `POST /v1/tasks`.

## Installation

```julia
using Pkg
Pkg.add(url = "https://github.com/sparkray-ai/SparkRay.jl")
```

Once registered in the Julia General registry:

```julia
using Pkg
Pkg.add("SparkRay")
```

## Quick Start

Create an API key in the [SparkRay Console](https://sparkray.ai/console/keys) and export `SPARKRAY_API_KEY`:

```bash
export SPARKRAY_API_KEY="sk-sr-..."
```

### 1. List Models (Free)

```julia
using SparkRay

client = SparkRayClient() # reads SPARKRAY_API_KEY
models = list_models(client)
for m in first(models["data"], 10)
    println(m["id"])
end
```

### 2. Quote and Run with an Exact `BigInt` Nano-Dollar USD Spend Cap

```julia
guarded = create_guarded_task(
    client;
    model = "bytedance/seedream-5.5/text-to-image",
    input = Dict("prompt" => "a paper boat on a graphite desk"),
    max_cost_usd = "0.05",
)

record = wait_for_task(client, guarded.task["taskId"])
println("Settled for ", record["cost"], " USD")
```

Or quote and submit separately:

```julia
quote_data = quote_task(
    client;
    model = "bytedance/seedream-5.5/text-to-image",
    input = Dict("prompt" => "a paper boat on a graphite desk"),
    max_cost_usd = "0.05",
)

created = create_task(
    client;
    model = "bytedance/seedream-5.5/text-to-image",
    input = Dict("prompt" => "a paper boat on a graphite desk"),
    expected_cost = quote_data["amountUsd"],
)
```

### 3. OpenAI-Compatible Chat Completions

```julia
completion = chat_completions(
    client;
    model = "openai/gpt-5-mini/chat",
    messages = [Dict("role" => "user", "content" => "Write a haiku about Julia.")],
)
println(completion["choices"][1]["message"]["content"])
```

## Development

```bash
julia --project=. -e 'using Pkg; Pkg.test()'
```

## License

MIT — see [LICENSE](LICENSE).
