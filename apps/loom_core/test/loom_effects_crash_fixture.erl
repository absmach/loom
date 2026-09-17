%% Disposable VM fixture: acknowledge effects, halt during another mutation,
%% reopen and prove receipts/fences and host rows agree without replaying writes.
-module(loom_effects_crash_fixture).
-export([run/0, envelope/1, start/0]).

start() ->
    case mnesia:create_schema([node()]) of ok -> ok; {error, {_, {already_exists, _}}} -> ok end,
    {ok, _} = application:ensure_all_started(mnesia),
    {ok, H} = loom_effects_mnesia:open(host_receipts, 64),
    case mnesia:create_table(host_values, [{attributes, [key, value]}, {disc_copies, [node()]}]) of
        {atomic, ok} -> ok; {aborted, {already_exists, host_values}} -> ok
    end,
    ok = mnesia:wait_for_tables([host_values], 10000), H.

run() ->
    [Dir, Mode] = init:get_plain_arguments(), application:set_env(mnesia, dir, Dir),
    H = start(), Done = envelope(<<"done">>), Stopped = envelope(<<"stopped">>), Pending = envelope(<<"pending">>),
    case Mode of
        "commit" ->
            [{ok, _} = loom_effects_mnesia:accept(H, E) || E <- [Done, Stopped, Pending]],
            {ok, #{outcome := completed}} = loom_effects_mnesia:complete(H, Done, fun() ->
                mnesia:write({host_values, done, 1}), #{<<"value">> => 1} end),
            {ok, #{outcome := cancelled}} = loom_effects_mnesia:cancel(H, Stopped),
            erlang:halt(0, [{flush, false}]);
        "interrupt" ->
            loom_effects_mnesia:complete(H, Pending, fun() ->
                mnesia:write({host_values, partial, 1}), erlang:halt(0, [{flush, false}]) end);
        "verify" ->
            {ok, D = #{outcome := completed}} = loom_effects_mnesia:inspect(H, Done),
            {ok, D} = loom_effects_mnesia:complete(H, Done, fun() -> error(replayed) end),
            {ok, D} = loom_effects_mnesia:cancel(H, Done),
            {ok, C = #{outcome := cancelled}} = loom_effects_mnesia:inspect(H, Stopped),
            {ok, C} = loom_effects_mnesia:complete(H, Stopped, fun() -> error(unfenced) end),
            {ok, #{outcome := running}} = loom_effects_mnesia:inspect(H, Pending),
            {atomic, [{host_values, done, 1}]} = mnesia:sync_transaction(fun() -> mnesia:read(host_values, done) end),
            {atomic, []} = mnesia:sync_transaction(fun() -> mnesia:read(host_values, partial) end),
            erlang:halt(0)
    end.

envelope(Id) ->
    Input = #{<<"id">> => Id}, {ok, Digest} = loom_protocol:digest(payload, #{schema_version => 1, value => Input}),
    #{schema_version => 1, instance_id => <<"host-test">>,
      scope => #{application => <<"host">>, tenant => <<"tenant">>, resource => <<"resource">>},
      workflow_id => Id, task_id => <<"task">>, attempt_id => <<"attempt">>, operation_id => Id,
      operation => <<"host.write">>, operation_version => <<"1">>, generation => 1,
      input => Input, input_digest => Digest, effect => idempotent_mutation,
      deadline_unix_ms => 4102444800000, max_output_bytes => 4096}.
