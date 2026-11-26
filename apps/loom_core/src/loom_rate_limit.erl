%% Shared rate limits: named token buckets that steps and journaled code draw
%% from, across every workflow of the instance.
%%
%%   rate_limits => #{<<"openai-tpm">> => #{limit => 200000, period_ms => 60000},
%%                    <<"per-user">> => #{limit => 10, period_ms => 60000, partition => tenant}}
%%
%% A limiter allows `limit` units per `period_ms`, refilled continuously, with a
%% burst of at most `limit`. Each distinct key (and, with `partition => tenant`,
%% each application and tenant) has its own bucket. Units are whatever the host
%% counts: requests, tokens, dollars.
%%
%% Operation steps declare `rate_limits`: their attempt is admitted only once
%% every listed bucket has the units, which are all taken together. Until then
%% the step waits as `ready` and is retried when the units will have refilled.
%% Journaled code acquires units with the `rate_limit` journal kind just before a
%% call, and may settle the actual amount afterwards (`rate_limit_settle`): the
%% difference is refunded or charged, so token limits follow real usage.
%%
%% Buckets live in one row per limiter, written under the store's writer lock,
%% so concurrent acquisitions never exceed a limit. A bucket that has refilled is
%% the same as no bucket and is dropped, so idle keys cost nothing; at most
%% `max_keys` buckets per limiter can be below full at once.
-module(loom_rate_limit).
-include_lib("loom_store/include/loom_store.hrl").
-export([valid/1, check_definition/2, admit/4, acquire/4, settle/5, list/2,
    step_requests/3]).

-define(MAX_LIMITERS, 64).
-define(MAX_LIMIT, 1000000000).
-define(DEFAULT_KEYS, 1024).
-define(MAX_KEYS, 4096).

%% Instance configuration.
valid(Limits) when is_map(Limits), map_size(Limits) =< ?MAX_LIMITERS ->
    lists:all(fun({Name, C}) -> id(Name) andalso valid_limiter(C) end, maps:to_list(Limits));
valid(_) -> false.

valid_limiter(#{limit := L, period_ms := P} = C) ->
    lists:all(fun(K) -> lists:member(K, [limit, period_ms, partition, max_keys]) end, maps:keys(C))
        andalso is_integer(L) andalso L >= 1 andalso L =< ?MAX_LIMIT
        andalso is_integer(P) andalso P >= 1000 andalso P =< 86400000
        %% Buckets are stored in units·ms, which storage keeps exact up to 2^53.
        andalso L * P =< 9007199254740991
        andalso lists:member(maps:get(partition, C, instance), [instance, tenant])
        andalso (fun(K) -> is_integer(K) andalso K >= 1 andalso K =< ?MAX_KEYS end)(maps:get(max_keys, C, ?DEFAULT_KEYS));
valid_limiter(_) -> false.

limiters(Options) -> maps:get(rate_limits, Options, #{}).

%% Submission-time check: every step's limiter is configured and its units fit.
%% Walks child, map, spawn and failure-handler definitions too.
check_definition(Definition, Options) ->
    Limiters = limiters(Options),
    case problems(Definition, Limiters) of
        [] -> ok;
        [{Path, Reason} | _] -> {error, #{schema_version => 1, code => invalid_input, path => Path, reason => Reason}}
    end.

problems(Definition, Limiters) ->
    Own = lists:append([step_problems(S, Limiters) || S <- maps:get(steps, Definition, [])]),
    Nested = lists:append(
        [problems(D, Limiters) || #{kind := Kind, definition := D} <- maps:get(steps, Definition, []), Kind =:= child orelse Kind =:= map] ++
        [problems(D, Limiters) || #{spawn := #{definitions := Defs}} <- maps:get(steps, Definition, []), #{definition := D} <- Defs] ++
        [problems(H, Limiters) || {ok, H} <- [maps:find(on_failure, Definition)]]),
    Own ++ Nested.

step_problems(#{id := Id, rate_limits := Requests}, Limiters) ->
    lists:append([case maps:find(Name, Limiters) of
        error -> [{[steps, Id, rate_limits, N - 1, limiter], {unknown_rate_limiter, Name}}];
        {ok, #{limit := Limit}} ->
            case maps:get(units, R, 1) =< Limit of
                true -> [];
                false -> [{[steps, Id, rate_limits, N - 1, units], units_exceed_limit}]
            end
    end || {N, R = #{limiter := Name}} <- lists:enumerate(Requests)]);
step_problems(_, _) -> [].

%% The buckets a step's attempt draws from: {Limiter, Partition, Key, Units}.
%% A key path that the run input lacks selects the shared `null` key.
step_requests(Step, Scope, Input) ->
    [{Name, Scope, key_value(maps:get(key, R, none), Input), maps:get(units, R, 1)}
        || R = #{limiter := Name} <- maps:get(rate_limits, Step, [])].

key_value(none, _) -> null;
key_value(Path, Input) -> text(lookup(Path, Input)).

lookup([], Value) -> Value;
lookup([K | Rest], Value) when is_map(Value) ->
    case maps:find(K, Value) of {ok, V} -> lookup(Rest, V); error -> null end;
lookup(_, _) -> null.

%% Keys are compared as canonical JSON, so 7 and "7" are different buckets.
text(Value) when is_binary(Value) -> Value;
text(null) -> null;
text(Value) -> iolist_to_binary(json:encode(Value)).

%% Dispatch admission for an operation step, inside the caller's transaction.
%% Returns ok (units taken, or none declared) or {wait, RetryAtUnixMs, Limiters}.
%% A resumed attempt of a step that yielded in code was already admitted: it
%% takes nothing again.
admit(Options, Project, Task, Store) ->
    Step = loom_workflow:step(Project, Task#task.id),
    case maps:get(rate_limits, Step, []) of
        [] -> ok;
        _ ->
            case resumed(Store, Task) of
                true -> ok;
                false ->
                    W = loom_workflow:metadata(Project),
                    Scope = maps:get(scope, maps:get(context, W)),
                    Requests = step_requests(Step, Scope, maps:get(input, maps:get(submission, W))),
                    Now = loom_clock:now_ms(),
                    case take(Store, limiters(Options), Requests, Now) of
                        ok -> ok;
                        {wait, Ms, Names} -> {wait, Now + Ms, Names};
                        %% The limiter was removed from the instance after submission:
                        %% nothing can ever admit it, so the step is denied.
                        {error, Reason} -> {error, Reason}
                    end
            end
    end.

resumed(Store, #task{project_id = W, id = T}) ->
    case lists:reverse(lists:keysort(#execution.attempt,
            [E || E = #execution{task_id = Id} <- loom_store:workflow_records(Store, executions, W), Id =:= T])) of
        [#execution{status = yielded} | _] -> true;
        _ -> false
    end.

%% One acquisition from journaled code, inside the caller's transaction:
%% {ok, Remaining} | {wait, Ms} | {error, Reason}.
acquire(Options, Store, Scope, {Name, Key, Units}) ->
    Now = loom_clock:now_ms(),
    case take(Store, limiters(Options), [{Name, Scope, Key, Units}], Now) of
        ok -> {ok, remaining(Store, limiters(Options), Name, Scope, Key, Now)};
        {wait, Ms, _} -> {wait, Ms};
        Error -> Error
    end.

%% Take every request's units, or none: {wait, Ms, Names} gives the longest wait.
take(Store, Limiters, Requests, Now) ->
    Checked = [check(Limiters, R) || R <- Requests],
    case [E || {error, _} = E <- Checked] of
        [Error | _] -> Error;
        [] ->
            %% Several requests may share a limiter row: apply them in order.
            {Rows, Waits} = lists:foldl(fun({Name, Config, Bucket, Units}, {Acc, W}) ->
                Row = maps:get(Name, Acc, read(Store, Name)),
                case draw(Row, Config, Bucket, Units, Now) of
                    {ok, Next} -> {Acc#{Name => Next}, W};
                    {wait, Ms} -> {Acc#{Name => Row}, [{Ms, Name} | W]}
                end
            end, {#{}, []}, Checked),
            case Waits of
                [] -> maps:foreach(fun(Name, Row) -> write(Store, Name, Row) end, Rows), ok;
                _ -> {wait, lists:max([Ms || {Ms, _} <- Waits]), lists:usort([N || {_, N} <- Waits])}
            end
    end.

check(Limiters, {Name, Scope, Key, Units}) ->
    case maps:find(Name, Limiters) of
        error -> {error, {unknown_rate_limiter, Name}};
        {ok, #{limit := Limit}} when Units > Limit -> {error, units_exceed_limit};
        {ok, Config} -> {Name, Config, bucket(Config, Scope, Key), Units}
    end.

bucket(Config, Scope, Key) ->
    case maps:get(partition, Config, instance) of
        instance -> {instance, Key};
        tenant -> {{maps:get(application, Scope), maps:get(tenant, Scope)}, Key}
    end.

%% Token bucket in integer units·ms: capacity limit*period, refilled at `limit`
%% per ms, so N units cost N*period. A bucket may go negative after a settle
%% charges more than was acquired; it then refills from below zero.
level(Row, Config, Bucket, Now) ->
    #{limit := L, period_ms := P} = Config,
    case maps:find(Bucket, maps:get(buckets, Row)) of
        {ok, {Scaled, At}} -> min(L * P, Scaled + max(0, Now - At) * L);
        error -> L * P
    end.

draw(Row, Config, Bucket, Units, Now) ->
    #{limit := L, period_ms := P} = Config,
    Level = level(Row, Config, Bucket, Now),
    Buckets = prune(Row, Config, Now),
    Need = Units * P,
    Full = map_size(Buckets) >= maps:get(max_keys, Config, ?DEFAULT_KEYS) andalso not maps:is_key(Bucket, Buckets),
    if
        Full -> {wait, max(1, lists:min([ceil_div(L * P - S - max(0, Now - At) * L, L) || {S, At} <- maps:values(Buckets)]))};
        Level >= Need -> {ok, Row#{buckets => Buckets#{Bucket => {Level - Need, Now}}}};
        true -> {wait, max(1, ceil_div(Need - Level, L))}
    end.

%% Drop buckets that have refilled: they are equal to no bucket.
prune(#{buckets := Buckets}, #{limit := L, period_ms := P}, Now) ->
    maps:filter(fun(_, {S, At}) -> S + max(0, Now - At) * L < L * P end, Buckets).

ceil_div(A, B) when A =< 0, B > 0 -> 0;
ceil_div(A, B) -> (A + B - 1) div B.

remaining(Store, Limiters, Name, Scope, Key, Now) ->
    Config = maps:get(Name, Limiters),
    level(read(Store, Name), Config, bucket(Config, Scope, Key), Now) div maps:get(period_ms, Config).

%% Correct an acquisition by the units actually used: Delta = Used - Acquired.
%% A negative delta refunds, a positive one charges (down to one period's debt).
settle(Options, Store, Scope, {Name, Key}, Delta) ->
    case maps:find(Name, limiters(Options)) of
        error -> {error, {unknown_rate_limiter, Name}};
        {ok, #{limit := L, period_ms := P} = Config} ->
            Now = loom_clock:now_ms(),
            Row = read(Store, Name),
            Bucket = bucket(Config, Scope, Key),
            Level = max(-L * P, min(L * P, level(Row, Config, Bucket, Now) - Delta * P)),
            write(Store, Name, Row#{buckets => (prune(Row, Config, Now))#{Bucket => {Level, Now}}}),
            ok
    end.

read(Store, Name) ->
    case loom_store:get(Store, capacity_controls, {rate_limit, Name}) of
        {ok, #capacity_control{data = Row}} -> Row;
        _ -> #{buckets => #{}}
    end.

write(Store, Name, Row) ->
    ok = loom_store:put(Store, capacity_controls, #capacity_control{id = {rate_limit, Name}, data = Row}).

%% Authorized read of every limiter and its buckets below full (busiest first,
%% at most 100 per limiter). Tenant-partitioned buckets of other scopes are
%% counted but not listed.
list(Instance, Context) ->
    Options = loom_instance:options(Instance),
    Checked = case loom_protocol:validate(context, Context) of
        {ok, _} -> loom_authorization:check(Options, observe_rate_limits, Context, #{});
        Invalid -> Invalid
    end,
    case Checked of
        ok ->
            Store = loom_services:store(Options), Now = loom_clock:now_ms(),
            Scope = maps:get(scope, Context),
            Rows = loom_store:read_transaction(Store, fun() ->
                maps:map(fun(Name, _) -> read(Store, Name) end, limiters(Options))
            end),
            {ok, #{schema_version => 1, limiters => [projection(Name, Config, maps:get(Name, Rows), Scope, Now)
                || {Name, Config} <- lists:sort(maps:to_list(limiters(Options)))]}};
        Error -> Error
    end.

projection(Name, #{limit := L, period_ms := P} = Config, Row, Scope, Now) ->
    Active = maps:to_list(prune(Row, Config, Now)),
    Visible = [{Key, level(Row, Config, B, Now)} || {B = {Part, Key}, _} <- Active,
        Part =:= instance orelse Part =:= {maps:get(application, Scope), maps:get(tenant, Scope)}],
    Busiest = lists:sublist(lists:keysort(2, Visible), 100),
    #{name => Name, limit => L, period_ms => P, partition => maps:get(partition, Config, instance),
        max_keys => maps:get(max_keys, Config, ?DEFAULT_KEYS), active_keys => length(Active),
        buckets => [#{key => Key, available => Level div P,
            full_in_ms => ceil_div(L * P - Level, L)} || {Key, Level} <- Busiest]}.

id(B) -> is_binary(B) andalso byte_size(B) > 0 andalso byte_size(B) =< 128
    andalso unicode:characters_to_binary(B, utf8, utf8) =:= B.
