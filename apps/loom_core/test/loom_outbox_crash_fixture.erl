%% Separate durable sender database, communicating with the qualified receiver VM.
-module(loom_outbox_crash_fixture).
-export([run/0]).

run() ->
    [Dir, PortString, Mode] = init:get_plain_arguments(), Port = list_to_integer(PortString),
    application:set_env(mnesia, dir, Dir),
    case mnesia:create_schema([node()]) of ok -> ok; {error, {_, {already_exists, _}}} -> ok end,
    {ok, _} = application:ensure_all_started(mnesia),
    {ok, H} = loom_outbox_mnesia:open(sender_outbox, #{limit => 2, max_attempts => 2,
        retry_delay_ms => 0, timeout_ms => 1000}),
    E = loom_effects_crash_fixture:envelope(<<"outbox-lost">>),
    Stop = loom_effects_crash_fixture:envelope(<<"outbox-stop">>),
    D = <<"qualified-receiver">>,
    C = #{authorize => fun(_, Destination, _) when Destination =:= D -> ok end,
        deliver => fun(Action, Destination, Envelope) when Destination =:= D ->
            Request = case Action of deliver -> execute; Other -> Other end,
            loom_effects_remote_fixture:request(Port, {Request, Envelope})
        end,
        verify => fun(_, Destination, Envelope, Result) when Destination =:= D ->
            {ok, Result} =:= loom_effects_remote_fixture:request(Port, {inspect, Envelope})
        end},
    case Mode of
        "queue" ->
            {ok, #{state := pending}} = loom_outbox_mnesia:enqueue(H, E, D),
            {ok, _} = loom_outbox_mnesia:enqueue(H, Stop, D),
            {ok, #{intent := fence, state := uncertain}} = loom_outbox_mnesia:request_cancel(H, Stop);
        "lose" ->
            {ok, #{state := pending, attempts := 0}} = loom_outbox_mnesia:inspect(H, E),
            {ok, #{intent := fence, fence_attempts := 0}} = loom_outbox_mnesia:inspect(H, Stop),
            %% The dispatch claim is durable before transport; kill the entire
            %% sender after receiver commit but before recording any evidence.
            loom_outbox_mnesia:dispatch(H, E, C#{deliver => fun(deliver, Destination, Original) when Destination =:= D ->
                {transport_error, closed} = loom_effects_remote_fixture:request(Port, {drop_reply, Original}),
                erlang:halt(0, [{flush, false}])
            end}),
            error(sender_did_not_halt);
        "recover" ->
            {ok, #{state := uncertain, attempts := 1, result := undefined}} = loom_outbox_mnesia:inspect(H, E),
            timer:sleep(2100),
            {ok, Rows} = loom_outbox_mnesia:pending(H, 2), 2 = length(Rows),
            {ok, #{state := settled, attempts := 2, result := #{outcome := completed,
                output := #{<<"writes">> := 1}}}} = loom_outbox_mnesia:dispatch(H, E, C),
            {ok, #{state := settled, fence_attempts := 1, result := Fence = #{outcome := cancelled}}} =
                loom_outbox_mnesia:dispatch(H, Stop, C),
            {ok, Fence} = loom_effects_remote_fixture:request(Port, {execute, Stop}),
            0 = loom_effects_remote_fixture:request(Port, {count, Stop}),
            1 = loom_effects_remote_fixture:request(Port, {count, E});
        "verify" ->
            {ok, #{state := settled, attempts := 2}} = loom_outbox_mnesia:inspect(H, E),
            {ok, #{state := settled, fence_attempts := 1}} = loom_outbox_mnesia:inspect(H, Stop),
            {ok, []} = loom_outbox_mnesia:pending(H, 2),
            {ok, #{attempts := 2}} = loom_outbox_mnesia:dispatch(H, E, C),
            {error, capacity_exhausted} = loom_outbox_mnesia:enqueue(H,
                loom_effects_crash_fixture:envelope(<<"full">>), D),
            1 = loom_effects_remote_fixture:request(Port, {count, E})
    end,
    erlang:halt(0, [{flush, false}]).
