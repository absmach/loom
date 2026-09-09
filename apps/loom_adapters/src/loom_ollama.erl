%% Bounded structured generation for local planning and review (no agent tools).
-module(loom_ollama).
-export([generate/3]).

generate(Prompt, Schema, #{model := Model} = Options) when
        (is_binary(Model) andalso byte_size(Model) > 0) orelse
        (is_list(Model) andalso Model =/= []) ->
    BaseUrl = string:trim(to_list(maps:get(base_url, Options, "http://127.0.0.1:11434")), trailing, "/"),
    Timeout = maps:get(timeout_ms, Options, 300000),
    Body = json:encode(#{
        model => unicode:characters_to_binary(Model),
        messages => [#{role => <<"user">>, content => unicode:characters_to_binary(Prompt)}],
        format => json:decode(unicode:characters_to_binary(Schema)),
        stream => false,
        think => false,
        keep_alive => maps:get(keep_alive, Options, 0),
        options => #{
            temperature => 0,
            num_ctx => maps:get(context_length, Options, 8192),
            num_predict => maps:get(max_tokens, Options, 2048)
        }
    }),
    Http = maps:get(http_client, Options, httpc),
    Request = {BaseUrl ++ "/api/chat", [], "application/json", iolist_to_binary(Body)},
    case Http:request(post, Request,
            [{timeout, Timeout}, {connect_timeout, min(Timeout, 10000)}], [{body_format, binary}]) of
        {ok, {{_, 200, _}, _, Response}} -> decode(Response, Model);
        {ok, {{_, Status, _}, _, Response}} ->
            {error, {ollama_http_error, Status, Response}};
        {error, Reason} -> {error, {ollama_request_failed, Reason}}
    end;
generate(_, _, _) ->
    {error, ollama_model_required}.

decode(Response, Model) ->
    try json:decode(Response) of
        #{<<"done_reason">> := <<"length">>} -> {error, ollama_output_truncated};
        #{<<"done">> := true, <<"message">> := #{<<"content">> := Content}} = Result when is_binary(Content) ->
            {ok, Content, #{model => Model,
                input_tokens => maps:get(<<"prompt_eval_count">>, Result, undefined),
                output_tokens => maps:get(<<"eval_count">>, Result, undefined)}};
        #{<<"error">> := Reason} -> {error, {ollama_error, Reason}};
        _ -> {error, invalid_ollama_response}
    catch error:_ -> {error, invalid_ollama_response} end.

to_list(Value) when is_binary(Value) -> unicode:characters_to_list(Value);
to_list(Value) when is_list(Value) -> Value.
