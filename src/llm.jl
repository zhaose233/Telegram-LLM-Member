module LLM

using PromptingTools

const PT = PromptingTools

export LLMClient, generate_text, run_tools

mutable struct LLMClient
    schema::PT.CustomOpenAISchema
    model::String
    api_key::String
    api_kwargs::NamedTuple
    http_kwargs::NamedTuple
    lock::ReentrantLock
end

"""
    LLMClient(; base_url, model, api_key, timeout, temperature, max_tokens)

Create a client for a local OpenAI-compatible API (for example llama.cpp
`llama-server --jinja`). Requests are serialized through a lock so multiple
chat workers do not thrash the local model/KV cache.
"""
function LLMClient(;
    base_url::AbstractString = "http://127.0.0.1:8080/v1",
    model::AbstractString = "local-model",
    api_key::AbstractString = "not-needed",
    timeout::Integer = 120,
    temperature::Real = 0.7,
    max_tokens::Integer = 1024,
)
    url = String(rstrip(strip(base_url), '/'))
    key = isempty(strip(api_key)) ? "not-needed" : String(strip(api_key))
    api_kwargs = (;
        url = url,
        temperature = Float64(temperature),
        max_tokens = Int(max_tokens),
    )
    http_kwargs = (;
        retry_non_idempotent = true,
        retries = 2,
        readtimeout = Int(timeout),
    )
    return LLMClient(
        PT.CustomOpenAISchema(),
        String(model),
        key,
        api_kwargs,
        http_kwargs,
        ReentrantLock(),
    )
end

"""
    generate_text(client, prompt; system_prompt=nothing)

Generate a plain text completion with the configured local model. When
`system_prompt` is given, it is sent as a real system message.
"""
function generate_text(client::LLMClient, prompt::AbstractString;
                       system_prompt::Union{Nothing,AbstractString} = nothing)
    input = if isnothing(system_prompt) || isempty(strip(system_prompt))
        prompt
    else
        PT.AbstractMessage[
            PT.SystemMessage(String(system_prompt)),
            PT.UserMessage(String(prompt)),
        ]
    end
    return lock(client.lock) do
        PT.aigenerate(
            client.schema,
            input;
            model = client.model,
            api_key = client.api_key,
            api_kwargs = client.api_kwargs,
            http_kwargs = client.http_kwargs,
            verbose = false,
        )
    end
end

"""
    run_tools(client, conversation, tools)

Run one `aitools` step and return the full updated conversation history.
"""
function run_tools(client::LLMClient, conversation::AbstractVector{<:PT.AbstractMessage}, tools)
    return lock(client.lock) do
        PT.aitools(
            client.schema,
            conversation;
            tools = tools,
            model = client.model,
            api_key = client.api_key,
            api_kwargs = client.api_kwargs,
            http_kwargs = client.http_kwargs,
            return_all = true,
            verbose = false,
        )
    end
end

end # module LLM
