using Test
using HTTP
using JSON3
using Sockets
using SparkRay

function with_mock_server(f::Function, handler::Function)
    sock = Sockets.listen(Sockets.localhost, 0)
    _, port = Sockets.getsockname(sock)
    close(sock)
    port_int = Int(port)
    server = HTTP.serve!(handler, "127.0.0.1", port_int; reuseaddr = true)
    base_url = "http://127.0.0.1:$(port_int)"
    try
        return f(base_url)
    finally
        close(server)
    end
end

@testset "SparkRay.jl" begin
    @testset "Client configuration" begin
        @test_throws ConfigurationError SparkRayClient(api_key = "   ")
        client = SparkRayClient(api_key = "sk-sr-test", base_url = "https://api.sparkray.ai///")
        @test client.base_url == "https://api.sparkray.ai"
    end

    @testset "SpendGuard BigInt nano-dollar validation" begin
        @test parse_nano_usd("0") == BigInt(0)
        @test parse_nano_usd("1") == BigInt(1_000_000_000)
        @test parse_nano_usd("0.05") == BigInt(50_000_000)
        @test parse_nano_usd("0.000000001") == BigInt(1)
        @test parse_nano_usd("12345.678901234") == parse(BigInt, "12345678901234")
        @test isnothing(parse_nano_usd("-0.01"))
        @test isnothing(parse_nano_usd("0.1234567890"))
        @test isnothing(parse_nano_usd("1e-5"))
        @test isnothing(parse_nano_usd(""))

        q = Dict("amountUsd" => "0.000000002", "currency" => "USD")
        ev = evaluate_quote(q; max_cost_usd = "0.000000002")
        @test ev.amount_nano_usd == BigInt(2)
        @test ev.worst_case_nano_usd == BigInt(2)
        @test_throws BudgetExceededError evaluate_quote(q; max_cost_usd = "0.000000001")

        # Worst-case maxAmountUsd governs cap enforcement
        q_max = Dict("amountUsd" => "0.03", "maxAmountUsd" => "0.08", "currency" => "USD")
        @test_throws BudgetExceededError evaluate_quote(q_max; max_cost_usd = "0.05")

        # Fail closed on non-USD, missing, malformed, and zero amounts
        @test_throws QuoteUnusableError evaluate_quote(Dict("amountUsd" => "0.01", "currency" => "EUR"); max_cost_usd = "1")
        @test_throws QuoteUnusableError evaluate_quote(Dict("currency" => "USD"); max_cost_usd = "1")
        @test_throws QuoteUnusableError evaluate_quote(Dict("amountUsd" => "0.00", "currency" => "USD"); max_cost_usd = "1")
        @test_throws QuoteUnusableError evaluate_quote(Dict("amountUsd" => "0.01", "maxAmountUsd" => "bad", "currency" => "USD"); max_cost_usd = "1")
        @test_throws ArgumentError evaluate_quote(q; max_cost_usd = "0")
    end

    @testset "GET /v1/models and GET /v1/models/{id}" begin
        seen_targets = String[]
        with_mock_server(function (req::HTTP.Request)
            @test HTTP.header(req, "Authorization") == "Bearer sk-sr-test"
            @test HTTP.header(req, "Accept") == "application/json"
            @test HTTP.header(req, "User-Agent") == "SparkRay.jl/$(SparkRay.SDK_VERSION)"
            push!(seen_targets, req.target)
            if req.target == "/v1/models"
                return HTTP.Response(
                    200,
                    ["Content-Type" => "application/json"],
                    JSON3.write(Dict(
                        "object" => "list",
                        "data" => [Dict("id" => "openai/gpt-5-mini/chat", "object" => "model")],
                    )),
                )
            end
            return HTTP.Response(
                200,
                ["Content-Type" => "application/json"],
                JSON3.write(Dict("id" => "openai/gpt-5-mini/chat", "object" => "model")),
            )
        end) do base_url
            client = SparkRayClient(api_key = "sk-sr-test", base_url = base_url)
            models = list_models(client)
            @test models["object"] == "list"
            @test models["data"][1]["id"] == "openai/gpt-5-mini/chat"

            model = get_model(client, "openai/gpt-5-mini/chat")
            @test model["id"] == "openai/gpt-5-mini/chat"
            @test seen_targets == ["/v1/models", "/v1/models/openai%2Fgpt-5-mini%2Fchat"]
        end
    end

    @testset "POST /v1/chat/completions" begin
        with_mock_server(function (req::HTTP.Request)
            @test req.method == "POST"
            @test req.target == "/v1/chat/completions"
            body = JSON3.read(String(req.body), Dict{String, Any})
            @test body["model"] == "openai/gpt-5-mini/chat"
            @test body["temperature"] == 0.2
            @test body["max_tokens"] == 64
            return HTTP.Response(
                200,
                ["Content-Type" => "application/json"],
                JSON3.write(Dict(
                    "id" => "chatcmpl_jl_1",
                    "model" => "openai/gpt-5-mini/chat",
                    "choices" => [Dict(
                        "index" => 0,
                        "message" => Dict("role" => "assistant", "content" => "Hello from Julia."),
                        "finish_reason" => "stop",
                    )],
                    "usage" => Dict("prompt_tokens" => 6, "completion_tokens" => 4, "total_tokens" => 10),
                )),
            )
        end) do base_url
            client = SparkRayClient(api_key = "sk-sr-test", base_url = base_url)
            res = chat_completions(
                client;
                model = "openai/gpt-5-mini/chat",
                messages = [Dict("role" => "user", "content" => "Say hi")],
                temperature = 0.2,
                max_tokens = 64,
            )
            @test res["id"] == "chatcmpl_jl_1"
            @test res["choices"][1]["message"]["content"] == "Hello from Julia."
        end
    end

    @testset "POST /api/v1/jobs/quote, spend cap, and POST /v1/tasks" begin
        uuid_re = r"^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"
        task_posts = Ref(0)
        captured_key = Ref("")

        with_mock_server(function (req::HTTP.Request)
            if req.target == "/api/v1/jobs/quote"
                body = JSON3.read(String(req.body), Dict{String, Any})
                price = body["model"] == "expensive/model" ? "0.15" : "0.04"
                return HTTP.Response(
                    200,
                    ["Content-Type" => "application/json"],
                    JSON3.write(Dict("data" => Dict("amountUsd" => price, "currency" => "USD"))),
                )
            elseif req.target == "/v1/tasks"
                task_posts[] += 1
                captured_key[] = HTTP.header(req, "Idempotency-Key")
                body = JSON3.read(String(req.body), Dict{String, Any})
                @test body["expectedCost"] == "0.04"
                return HTTP.Response(
                    200,
                    ["Content-Type" => "application/json"],
                    JSON3.write(Dict(
                        "taskId" => "tsk_jl_1",
                        "state" => "queued",
                        "estimatedCost" => "0.04",
                    )),
                )
            end
            return HTTP.Response(404, "Not found")
        end) do base_url
            client = SparkRayClient(api_key = "sk-sr-test", base_url = base_url)

            # Eager validation fails before network call
            @test_throws ArgumentError quote_task(client; model = "m", max_cost_usd = "0")

            # Quote within cap succeeds
            q = quote_task(
                client;
                model = "bytedance/seedream-5.5/text-to-image",
                input = Dict("prompt" => "graphite desk"),
                max_cost_usd = "0.05",
            )
            @test q["amountUsd"] == "0.04"

            # Guarded task exceeding cap aborts before POST /v1/tasks
            @test_throws BudgetExceededError create_guarded_task(
                client;
                model = "expensive/model",
                input = Dict("prompt" => "expensive"),
                max_cost_usd = "0.05",
            )
            @test task_posts[] == 0

            # Guarded task within cap submits with expectedCost and auto UUID Idempotency-Key
            guarded = create_guarded_task(
                client;
                model = "bytedance/seedream-5.5/text-to-image",
                input = Dict("prompt" => "paper boat"),
                max_cost_usd = "0.05",
            )
            @test task_posts[] == 1
            @test occursin(uuid_re, captured_key[])
            @test guarded.task["taskId"] == "tsk_jl_1"
            @test guarded.task["idempotencyKey"] == captured_key[]
            @test guarded.evaluation.amount_usd == "0.04"
        end
    end

    @testset "GET /v1/tasks/{id}, wait_for_task, and API errors" begin
        polls = Ref(0)
        with_mock_server(function (req::HTTP.Request)
            if req.target == "/v1/tasks/tsk_ok"
                polls[] += 1
                if polls[] < 3
                    return HTTP.Response(
                        200,
                        ["Content-Type" => "application/json"],
                        JSON3.write(Dict("taskId" => "tsk_ok", "state" => "running", "settled" => false)),
                    )
                end
                return HTTP.Response(
                    200,
                    ["Content-Type" => "application/json"],
                    JSON3.write(Dict(
                        "taskId" => "tsk_ok",
                        "state" => "succeeded",
                        "settled" => true,
                        "cost" => "0.04",
                    )),
                )
            elseif req.target == "/v1/tasks/tsk_fail"
                return HTTP.Response(
                    200,
                    ["Content-Type" => "application/json"],
                    JSON3.write(Dict(
                        "taskId" => "tsk_fail",
                        "state" => "failed",
                        "settled" => true,
                        "error" => Dict("message" => "Unsupported resolution"),
                    )),
                )
            elseif req.target == "/v1/tasks/tsk_slow"
                return HTTP.Response(
                    200,
                    ["Content-Type" => "application/json"],
                    JSON3.write(Dict("taskId" => "tsk_slow", "state" => "running", "settled" => false)),
                )
            elseif req.target == "/v1/models"
                return HTTP.Response(
                    401,
                    ["Content-Type" => "application/json", "x-request-id" => "req_jl_401"],
                    JSON3.write(Dict("error" => Dict("message" => "Invalid API key"))),
                )
            end
            return HTTP.Response(404, "Not found")
        end) do base_url
            client = SparkRayClient(api_key = "sk-sr-test", base_url = base_url)
            record = wait_for_task(client, "tsk_ok"; poll_interval = 0.01, timeout = 2.0)
            @test polls[] == 3
            @test record["state"] == "succeeded"
            @test record["cost"] == "0.04"

            @test_throws TaskFailedError wait_for_task(client, "tsk_fail"; poll_interval = 0.01, timeout = 1.0)
            @test_throws WaitTimeoutError wait_for_task(client, "tsk_slow"; poll_interval = 0.01, timeout = 0.03)

            err = try
                list_models(client)
                nothing
            catch e
                e
            end
            @test err isa APIError
            @test err.status == 401
            @test err.request_id == "req_jl_401"
            @test err.message == "Invalid API key"
        end
    end
end
