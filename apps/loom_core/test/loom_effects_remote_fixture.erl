%% TEST ONLY: trusted loopback transport to a separate receiver VM/database.
%% No authentication or production transport API is provided by this fixture.
-module(loom_effects_remote_fixture).
-export([run/0, request/2]).

run() ->
    %% Bound orphan lifetime even if the test runner fails during startup.
    spawn(fun() -> timer:sleep(60000), erlang:halt(2) end),
    case init:get_plain_arguments() of
        ["receiver", Dir] ->
            application:set_env(mnesia, dir, Dir),
            H = loom_effects_crash_fixture:start(),
            ets:new(remote_jobs, [named_table, public]),
            {ok, Socket} = gen_tcp:listen(0, options() ++ [{ip, {127, 0, 0, 1}}]),
            {ok, {_, Port}} = inet:sockname(Socket),
            io:format("READY ~B~n", [Port]),
            listen(Socket, H);
        ["sender", PortString] ->
            E = loom_effects_crash_fixture:envelope(<<"sender-died">>),
            {ok, #{outcome := running}} = request(list_to_integer(PortString), {start, E}),
            %% The remote worker remains blocked in its own VM after sender death.
            erlang:halt(0, [{flush, false}])
    end.

options() -> [binary, {packet, 4}, {packet_size, 65536}, {active, false}].

request(Port, Request) ->
    {ok, S} = gen_tcp:connect({127, 0, 0, 1}, Port, options(), 3000),
    try
        ok = gen_tcp:send(S, term_to_binary(Request)),
        case gen_tcp:recv(S, 0, 3000) of
            {ok, Bytes} -> binary_to_term(Bytes, [safe]);
            {error, Reason} -> {transport_error, Reason}
        end
    after gen_tcp:close(S) end.

listen(Socket, H) ->
    {ok, S} = gen_tcp:accept(Socket),
    Pid = spawn(fun() -> receive {socket, S} -> serve(S, H) end end),
    ok = gen_tcp:controlling_process(S, Pid),
    Pid ! {socket, S},
    listen(Socket, H).

serve(S, H) ->
    try
        {ok, Bytes} = gen_tcp:recv(S, 0, 3000),
        Reply = handle(binary_to_term(Bytes, [safe]), H),
        case Reply of drop -> ok; _ -> gen_tcp:send(S, term_to_binary(Reply)) end
    after gen_tcp:close(S) end.

handle(halt, _) -> erlang:halt(0, [{flush, false}]);
handle({drop_request, _}, _) -> drop;
handle({drop_reply, E}, H) -> {ok, _} = execute(H, E), drop;
handle({drop_fence_reply, E}, H) -> {ok, _} = loom_effects_mnesia:fence(H, E), drop;
handle({execute, E}, H) -> execute(H, E);
handle({finish, E}, H) -> complete(H, E);
handle({fence, E}, H) -> loom_effects_mnesia:fence(H, E);
handle({inspect, E}, H) -> loom_effects_mnesia:inspect(H, E);
handle({start, E}, H) ->
    Result = loom_effects_mnesia:accept(H, E),
    case Result of
        {ok, #{outcome := running}} ->
            Pid = spawn(fun() -> receive {go, Caller, Ref} -> Caller ! {Ref, complete(H, E)} end end),
            ets:insert(remote_jobs, {key(E), Pid});
        _ -> ok
    end,
    Result;
handle({release, E}, _) ->
    [{_, Pid}] = ets:lookup(remote_jobs, key(E)),
    Ref = make_ref(), Pid ! {go, self(), Ref},
    receive {Ref, Result} -> Result after 3000 -> error(worker_timeout) end;
handle({count, E}, _) ->
    {atomic, Count} = mnesia:sync_transaction(fun() -> count(E) end), Count.

execute(H, E) ->
    case loom_effects_mnesia:accept(H, E) of
        {ok, #{outcome := running}} -> complete(H, E);
        Result -> Result
    end.

complete(H, E) -> loom_effects_mnesia:complete(H, E, fun() ->
    Count = count(E) + 1,
    mnesia:write({host_values, key(E), Count}),
    #{<<"writes">> => Count}
end).

key(E) -> maps:with([instance_id, scope, operation_id], E).
count(E) -> case mnesia:read(host_values, key(E), write) of
    [] -> 0;
    [{host_values, _, Count}] -> Count
end.
