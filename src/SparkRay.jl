module SparkRay

using HTTP
using JSON3
using UUIDs

export SparkRayClient,
       SparkRayError,
       ConfigurationError,
       APIError,
       QuoteUnusableError,
       BudgetExceededError,
       TaskFailedError,
       WaitTimeoutError,
       QuoteEvaluation,
       list_models,
       get_model,
       chat_completions,
       quote_task,
       create_task,
       create_guarded_task,
       get_task,
       wait_for_task,
       parse_nano_usd,
       evaluate_quote

const DEFAULT_BASE_URL = "https://api.sparkray.ai"
const SDK_VERSION = "0.1.0"
const NANO_SCALE = BigInt(1_000_000_000)
const WIRE_DECIMAL_RE = r"^(\d+)(?:\.(\d{1,9}))?$"
const TERMINAL_STATES = Set(["succeeded", "completed", "failed", "canceled", "cancelled", "expired"])

# ---------------------------------------------------------------------------
# Errors
# ---------------------------------------------------------------------------

abstract type SparkRayError <: Exception end

struct ConfigurationError <: SparkRayError
    message::String
end

Base.showerror(io::IO, e::ConfigurationError) = print(io, "ConfigurationError: ", e.message)

struct APIError <: SparkRayError
    message::String
    status::Int
    request_id::Union{String, Nothing}
    body::Any
end

function Base.showerror(io::IO, e::APIError)
    print(io, "APIError (HTTP ", e.status)
    if !isnothing(e.request_id) && !isempty(e.request_id)
        print(io, ", request_id=", e.request_id)
    end
    print(io, "): ", e.message)
end

struct QuoteUnusableError <: SparkRayError
    reason::String
    quote_payload::Any
end

Base.showerror(io::IO, e::QuoteUnusableError) =
    print(io, "QuoteUnusableError: quote is unusable (", e.reason, ")")

struct BudgetExceededError <: SparkRayError
    worst_case_usd::String
    max_cost_usd::String
    quote_payload::Any
end

Base.showerror(io::IO, e::BudgetExceededError) =
    print(
        io,
        "BudgetExceededError: quote worst-case ",
        e.worst_case_usd,
        " USD exceeds spend cap ",
        e.max_cost_usd,
        " USD",
    )

struct TaskFailedError <: SparkRayError
    task_id::String
    message::String
    record::Any
end

Base.showerror(io::IO, e::TaskFailedError) =
    print(io, "TaskFailedError: task ", e.task_id, " failed: ", e.message)

struct WaitTimeoutError <: SparkRayError
    task_id::String
end

Base.showerror(io::IO, e::WaitTimeoutError) =
    print(io, "WaitTimeoutError: timed out waiting for task ", e.task_id)

# ---------------------------------------------------------------------------
# Exact BigInt Nano-Dollar Spend Guard
# ---------------------------------------------------------------------------

struct QuoteEvaluation
    amount_usd::String
    amount_nano_usd::BigInt
    worst_case_usd::String
    worst_case_nano_usd::BigInt
    max_cost_usd::Union{String, Nothing}
    max_cost_nano_usd::Union{BigInt, Nothing}
end

"""
    parse_nano_usd(value::AbstractString) -> Union{BigInt, Nothing}

Parse a non-negative wire decimal USD string (up to 9 fractional digits) into an
exact `BigInt` count of nano-dollars (`1 USD = 1_000_000_000` nano-dollars), or
return `nothing` if malformed.
"""
function parse_nano_usd(value::AbstractString)::Union{BigInt, Nothing}
    m = match(WIRE_DECIMAL_RE, value)
    isnothing(m) && return nothing
    whole = parse(BigInt, m.captures[1])
    frac_raw = isnothing(m.captures[2]) ? "" : m.captures[2]
    frac = parse(BigInt, rpad(frac_raw, 9, '0'))
    return whole * NANO_SCALE + frac
end

"""
    evaluate_quote(quote_payload; max_cost_usd=nothing) -> QuoteEvaluation

Validate a quote dictionary returned by `POST /api/v1/jobs/quote` using exact
`BigInt` nano-dollar math. Fails closed when currency is not `"USD"`, when the
quoted amount is missing, malformed, or non-positive, or when worst-case cost
(`max(amountUsd, maxAmountUsd)`) exceeds `max_cost_usd`.
"""
function evaluate_quote(
    quote_payload;
    max_cost_usd::Union{AbstractString, Nothing} = nothing,
)::QuoteEvaluation
    cap_nano::Union{BigInt, Nothing} = nothing
    cap_str::Union{String, Nothing} = nothing
    if !isnothing(max_cost_usd)
        cap_str = String(max_cost_usd)
        cap_nano = parse_nano_usd(cap_str)
        if isnothing(cap_nano) || cap_nano <= 0
            throw(
                ArgumentError(
                    "max_cost_usd must be a positive decimal USD string (up to 9 fractional digits)",
                ),
            )
        end
    end

    if !(quote_payload isa AbstractDict)
        throw(QuoteUnusableError("invalid_response", quote_payload))
    end

    currency = _lookup_field(quote_payload, "currency")
    if !isnothing(currency) && string(currency) != "USD"
        throw(QuoteUnusableError("unsupported_currency", quote_payload))
    end

    raw_amount = _lookup_field(quote_payload, "amountUsd")
    if isnothing(raw_amount) || (raw_amount isa AbstractString && isempty(raw_amount))
        raw_amount = _lookup_field(quote_payload, "amount")
    end
    if isnothing(raw_amount) || !(raw_amount isa AbstractString) || isempty(raw_amount)
        throw(QuoteUnusableError("missing_amount", quote_payload))
    end

    amount_str = String(raw_amount)
    amount_nano = parse_nano_usd(amount_str)
    isnothing(amount_nano) && throw(QuoteUnusableError("malformed_amount", quote_payload))
    amount_nano <= 0 && throw(QuoteUnusableError("non_positive_amount", quote_payload))

    worst_case_usd = amount_str
    worst_case_nano = amount_nano

    raw_max = _lookup_field(quote_payload, "maxAmountUsd")
    if !isnothing(raw_max)
        if !(raw_max isa AbstractString) || isempty(raw_max)
            throw(QuoteUnusableError("malformed_max_amount", quote_payload))
        end
        max_str = String(raw_max)
        max_nano = parse_nano_usd(max_str)
        isnothing(max_nano) && throw(QuoteUnusableError("malformed_max_amount", quote_payload))
        if max_nano > worst_case_nano
            worst_case_nano = max_nano
            worst_case_usd = max_str
        end
    end

    if !isnothing(cap_nano) && worst_case_nano > cap_nano
        throw(BudgetExceededError(worst_case_usd, cap_str::String, quote_payload))
    end

    return QuoteEvaluation(
        amount_str,
        amount_nano,
        worst_case_usd,
        worst_case_nano,
        cap_str,
        cap_nano,
    )
end

# ---------------------------------------------------------------------------
# Client
# ---------------------------------------------------------------------------

"""
    SparkRayClient(; api_key=get(ENV, "SPARKRAY_API_KEY", ""), base_url="https://api.sparkray.ai", timeout=30)

HTTP client for the SparkRay unified multimodal AI API with direct USD
pay-as-you-go metering and exact `BigInt` nano-dollar spend guards.
"""
struct SparkRayClient
    api_key::String
    base_url::String
    timeout::Int

    function SparkRayClient(;
        api_key::AbstractString = get(ENV, "SPARKRAY_API_KEY", ""),
        base_url::AbstractString = DEFAULT_BASE_URL,
        timeout::Real = 30,
    )
        key = strip(String(api_key))
        isempty(key) && throw(
            ConfigurationError(
                "Missing SparkRay API key (set SPARKRAY_API_KEY or pass api_key=...)",
            ),
        )
        normalized = rstrip(strip(String(base_url)), '/')
        isempty(normalized) && throw(ConfigurationError("base_url must not be empty"))
        timeout <= 0 && throw(ConfigurationError("timeout must be positive"))
        return new(String(key), String(normalized), round(Int, timeout))
    end
end

"""
    list_models(client::SparkRayClient) -> Dict{String, Any}

List models available to the configured API key (`GET /v1/models`). Free and read-only.
"""
function list_models(client::SparkRayClient)
    return _request_json(client, "GET", "/v1/models")
end

"""
    get_model(client::SparkRayClient, model_id::AbstractString) -> Dict{String, Any}

Fetch metadata for a single model (`GET /v1/models/{model_id}`).
"""
function get_model(client::SparkRayClient, model_id::AbstractString)
    encoded = HTTP.URIs.escapeuri(String(model_id))
    return _request_json(client, "GET", "/v1/models/$(encoded)")
end

"""
    chat_completions(client::SparkRayClient; model, messages, temperature=nothing, max_tokens=nothing, stream=nothing, extra=nothing)

Run an OpenAI-compatible chat completion (`POST /v1/chat/completions`).
"""
function chat_completions(
    client::SparkRayClient;
    model::AbstractString,
    messages::AbstractVector,
    temperature::Union{Real, Nothing} = nothing,
    max_tokens::Union{Integer, Nothing} = nothing,
    stream::Union{Bool, Nothing} = nothing,
    extra::Union{AbstractDict, Nothing} = nothing,
)
    payload = Dict{String, Any}(
        "model" => String(model),
        "messages" => messages,
    )
    !isnothing(temperature) && (payload["temperature"] = temperature)
    !isnothing(max_tokens) && (payload["max_tokens"] = Int(max_tokens))
    !isnothing(stream) && (payload["stream"] = stream)
    if !isnothing(extra)
        for (k, v) in extra
            payload[string(k)] = v
        end
    end
    return _request_json(client, "POST", "/v1/chat/completions"; body = payload)
end

"""
    quote_task(client::SparkRayClient; model, input=Dict{String, Any}(), max_cost_usd=nothing)

Estimate the USD cost of a task without creating or reserving anything
(`POST /api/v1/jobs/quote`). When `max_cost_usd` is provided, validates the cap
eagerly and enforces it with exact `BigInt` nano-dollar math.
"""
function quote_task(
    client::SparkRayClient;
    model::AbstractString,
    input::AbstractDict = Dict{String, Any}(),
    max_cost_usd::Union{AbstractString, Nothing} = nothing,
)
    if !isnothing(max_cost_usd)
        cap = parse_nano_usd(String(max_cost_usd))
        if isnothing(cap) || cap <= 0
            throw(
                ArgumentError(
                    "max_cost_usd must be a positive decimal USD string (up to 9 fractional digits)",
                ),
            )
        end
    end

    raw = _request_json(
        client,
        "POST",
        "/api/v1/jobs/quote";
        body = Dict{String, Any}("model" => String(model), "input" => input),
    )
    quote_payload = (raw isa AbstractDict && get(raw, "data", nothing) isa AbstractDict) ? raw["data"] : raw
    if !isnothing(max_cost_usd)
        evaluate_quote(quote_payload; max_cost_usd = max_cost_usd)
    end
    return quote_payload
end

"""
    create_task(client::SparkRayClient; model, input=Dict{String, Any}(), expected_cost=nothing, idempotency_key=nothing)

Submit a paid asynchronous task (`POST /v1/tasks`), attaching an `Idempotency-Key`
header (auto-generated UUID v4 if omitted) and forwarding `expectedCost` when supplied.
"""
function create_task(
    client::SparkRayClient;
    model::AbstractString,
    input::AbstractDict = Dict{String, Any}(),
    expected_cost::Union{AbstractString, Nothing} = nothing,
    idempotency_key::Union{AbstractString, Nothing} = nothing,
)
    key = if !isnothing(idempotency_key) && !isempty(strip(String(idempotency_key)))
        strip(String(idempotency_key))
    else
        string(UUIDs.uuid4())
    end
    payload = Dict{String, Any}(
        "model" => String(model),
        "input" => input,
    )
    !isnothing(expected_cost) && (payload["expectedCost"] = String(expected_cost))

    res = _request_json(
        client,
        "POST",
        "/v1/tasks";
        body = payload,
        extra_headers = ["Idempotency-Key" => key],
    )
    if res isa Dict{String, Any} && !haskey(res, "idempotencyKey")
        res["idempotencyKey"] = key
    end
    return res
end

"""
    create_guarded_task(client::SparkRayClient; model, input=Dict{String, Any}(), max_cost_usd, idempotency_key=nothing)

Quote a task, enforce `max_cost_usd` with exact `BigInt` nano-dollar math, and
submit `POST /v1/tasks` with `expectedCost` set to the quoted USD amount.
"""
function create_guarded_task(
    client::SparkRayClient;
    model::AbstractString,
    input::AbstractDict = Dict{String, Any}(),
    max_cost_usd::AbstractString,
    idempotency_key::Union{AbstractString, Nothing} = nothing,
)
    cap = parse_nano_usd(String(max_cost_usd))
    if isnothing(cap) || cap <= 0
        throw(
            ArgumentError(
                "max_cost_usd must be a positive decimal USD string (up to 9 fractional digits)",
            ),
        )
    end

    quote_payload = quote_task(client; model = model, input = input)
    evaluation = evaluate_quote(quote_payload; max_cost_usd = max_cost_usd)
    task = create_task(
        client;
        model = model,
        input = input,
        expected_cost = evaluation.amount_usd,
        idempotency_key = idempotency_key,
    )
    return (quote_data = quote_payload, evaluation = evaluation, task = task)
end

"""
    get_task(client::SparkRayClient, task_id::AbstractString) -> Dict{String, Any}

Fetch the current status and outputs of a task (`GET /v1/tasks/{task_id}`).
"""
function get_task(client::SparkRayClient, task_id::AbstractString)
    encoded = HTTP.URIs.escapeuri(String(task_id))
    return _request_json(client, "GET", "/v1/tasks/$(encoded)")
end

"""
    wait_for_task(client::SparkRayClient, task_id::AbstractString; poll_interval=2.0, timeout=120.0) -> Dict{String, Any}

Poll `GET /v1/tasks/{task_id}` until the task reaches a terminal state or `timeout` seconds elapse.
"""
function wait_for_task(
    client::SparkRayClient,
    task_id::AbstractString;
    poll_interval::Real = 2.0,
    timeout::Real = 120.0,
)
    deadline_ns = time_ns() + round(UInt64, max(0.0, Float64(timeout)) * 1e9)
    while true
        record = get_task(client, task_id)
        state = lowercase(string(get(record, "state", "")))
        settled = get(record, "settled", false) === true
        if state in TERMINAL_STATES || settled
            if state == "failed"
                err = get(record, "error", nothing)
                msg = (err isa AbstractDict && haskey(err, "message")) ? string(err["message"]) : "Task failed"
                throw(TaskFailedError(String(task_id), msg, record))
            end
            return record
        end

        now_ns = time_ns()
        if now_ns >= deadline_ns
            throw(WaitTimeoutError(String(task_id)))
        end

        remaining_s = (deadline_ns - now_ns) / 1e9
        sleep(min(max(0.005, Float64(poll_interval)), remaining_s))
    end
end

# ---------------------------------------------------------------------------
# Internal Helpers
# ---------------------------------------------------------------------------

function _lookup_field(d::AbstractDict, key::String)
    haskey(d, key) && return d[key]
    sym = Symbol(key)
    haskey(d, sym) && return d[sym]
    return nothing
end

function _parse_json_safe(raw::AbstractString)
    trimmed = strip(raw)
    isempty(trimmed) && return Dict{String, Any}()
    try
        return JSON3.read(trimmed, Dict{String, Any})
    catch
        try
            return JSON3.read(trimmed)
        catch
            return String(raw)
        end
    end
end

function _extract_error_message(parsed, raw::String, status::Int)::String
    if parsed isa AbstractDict
        err = _lookup_field(parsed, "error")
        if err isa AbstractDict
            msg = _lookup_field(err, "message")
            if !isnothing(msg) && !isempty(strip(string(msg)))
                return string(msg)
            end
        end
        msg = _lookup_field(parsed, "message")
        if !isnothing(msg) && !isempty(strip(string(msg)))
            return string(msg)
        end
    end
    trimmed = strip(raw)
    return isempty(trimmed) ? "HTTP $(status)" : trimmed
end

function _request_json(
    client::SparkRayClient,
    method::String,
    path::String;
    body = nothing,
    extra_headers::Vector{Pair{String, String}} = Pair{String, String}[],
)
    url = client.base_url * path
    headers = Pair{String, String}[
        "Authorization" => "Bearer $(client.api_key)",
        "Accept" => "application/json",
        "User-Agent" => "SparkRay.jl/$(SDK_VERSION)",
    ]
    append!(headers, extra_headers)

    payload_bytes = UInt8[]
    if !isnothing(body)
        push!(headers, "Content-Type" => "application/json")
        payload_bytes = Vector{UInt8}(codeunits(JSON3.write(body)))
    end

    resp = HTTP.request(
        method,
        url,
        headers,
        payload_bytes;
        status_exception = false,
        readtimeout = client.timeout,
    )

    raw_body = String(resp.body)
    parsed = _parse_json_safe(raw_body)
    req_id_raw = HTTP.header(resp, "x-request-id", "")
    request_id = isempty(req_id_raw) ? nothing : req_id_raw

    if resp.status < 200 || resp.status >= 300
        message = _extract_error_message(parsed, raw_body, resp.status)
        throw(APIError(message, Int(resp.status), request_id, parsed))
    end

    return parsed
end

end # module SparkRay
