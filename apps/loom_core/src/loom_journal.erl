%% Durable sub-step journal for journaled operations (agent step contract J1).
%%
%% Worker code wraps each model call, tool call or other effect in an entry with
%% a stable key. `begin` commits the entry's intent before the effect; `commit`
%% records its bounded result. Entries belong to the step, not the attempt, so a
%% later attempt receives `completed` (or `failed`) for recorded work and runs
%% only what is new. Asking for an existing key with a different effect or input
%% is a divergence and fails the attempt finally.
%%
%% An open entry left by a lost attempt is resolved by its effect class:
%% read_only and idempotent_mutation run again (the key is the idempotency key);
%% billable and uncertain_mutation stay unresolved, so the run suspends for
%% inspection. Only registrations declaring `journaled: true` may journal; that
%% is the host's attestation that every external effect goes through entries.
-module(loom_journal).
-include_lib("loom_store/include/loom_store.hrl").
-export([callback/2, begin_entry/3, commit/3, recoverable/3, list/3, projection/1]).

-define(MAX_ENTRIES, 256).
-define(MAX_VALUE_BYTES, 65536).
-define(MAX_STEP_BYTES, 1048576).
-define(EFFECTS, [read_only, billable, idempotent_mutation, uncertain_mutation]).

%% Closure injected into a journaled embedded operation's options.
callback(Options, Envelope) ->
    fun(#{action := begin_entry} = Request) -> begin_entry(Options, Envelope, Request);
       (#{action := commit} = Request) -> commit(Options, Envelope, Request);
       (_) -> err(invalid_request)
    end.

begin_entry(Options, Envelope, #{key := Key, effect := Effect} = Request) ->
    Input = maps:get(input, Request, null),
    case {valid_key(Key), lists:member(Effect, ?EFFECTS), digest(Input)} of
        {true, true, {ok, Digest}} ->
            Store = loom_services:store(Options),
            loom_store:transaction(Store, fun() ->
                case current(Store, Options, Envelope) of
                    {ok, E} -> begin_current(Store, Envelope, E, Key, Effect, Digest);
                    Error -> Error
                end
            end);
        {_, _, {error, _} = Error} -> Error;
        _ -> err(invalid_request)
    end;
begin_entry(_, _, _) -> err(invalid_request).

begin_current(Store, Envelope, E, Key, Effect, Digest) ->
    Id = id(Envelope, Key), Now = erlang:system_time(millisecond),
    Attempt = E#execution.id,
    case loom_store:get(Store, journal_entries, Id) of
        {error, not_found} ->
            case length(entries(Store, Envelope)) < ?MAX_ENTRIES of
                true ->
                    put(Store, Id, #{version => 1, key => Key, kind => call, effect => Effect,
                        input_digest => Digest, status => open, attempt_id => Attempt,
                        generation => E#execution.attempt, began_at_unix_ms => Now,
                        finished_at_unix_ms => null, result => null, receipt_ref => null, reused_count => 0}),
                    {ok, #{state => new}};
                false -> err(journal_limit_reached)
            end;
        {ok, #journal_entry{data = #{effect := Effect, input_digest := Digest} = D}} ->
            resolve(Store, Id, D, Attempt, E#execution.attempt);
        {ok, _} -> err(journal_divergence)
    end.

resolve(Store, Id, #{status := Status} = D, Attempt, _) when Status =:= completed; Status =:= failed ->
    %% Count each later attempt's reuse once; the recorded result never changes.
    Reused = case maps:get(attempt_id, D) =:= Attempt orelse maps:get(last_reused_by, D, none) =:= Attempt of
        true -> D;
        false -> D#{reused_count => maps:get(reused_count, D, 0) + 1, last_reused_by => Attempt}
    end,
    case Reused =:= D of true -> ok; false -> put(Store, Id, Reused) end,
    {ok, #{state => Status, result => maps:get(result, D), reused => maps:get(attempt_id, D) =/= Attempt}};
resolve(_, _, #{status := open, attempt_id := Attempt}, Attempt, _) -> {ok, #{state => new}};
resolve(Store, Id, #{status := open, effect := Effect} = D, Attempt, Generation) ->
    case safe(Effect) of
        true -> put(Store, Id, D#{attempt_id => Attempt, generation => Generation,
                    began_at_unix_ms => erlang:system_time(millisecond)}),
                {ok, #{state => new, resumed => true}};
        false -> err(journal_entry_unresolved)
    end.

commit(Options, Envelope, #{key := Key, outcome := Outcome} = Request)
        when Outcome =:= completed; Outcome =:= failed ->
    Result = maps:get(result, Request, null),
    Receipt = maps:get(receipt_ref, Request, null),
    case {valid_key(Key), bounded(Result), Receipt =:= null orelse valid_key(Receipt)} of
        {true, {ok, Size}, true} ->
            Store = loom_services:store(Options),
            loom_store:transaction(Store, fun() ->
                case current(Store, Options, Envelope) of
                    {ok, E} -> commit_current(Store, Envelope, E, Key, Outcome, Result, Receipt, Size);
                    Error -> Error
                end
            end);
        {_, {error, _} = Error, _} -> Error;
        _ -> err(invalid_request)
    end;
commit(_, _, _) -> err(invalid_request).

commit_current(Store, Envelope, E, Key, Outcome, Result, Receipt, Size) ->
    Id = id(Envelope, Key), Attempt = E#execution.id,
    case loom_store:get(Store, journal_entries, Id) of
        {ok, #journal_entry{data = #{status := open, attempt_id := Attempt} = D}} ->
            Used = lists:sum([value_size(maps:get(result, Other)) || #journal_entry{id = OtherId, data = Other} <- entries(Store, Envelope), OtherId =/= Id]),
            case Used + Size =< ?MAX_STEP_BYTES of
                true ->
                    put(Store, Id, D#{status => Outcome, result => Result, receipt_ref => Receipt,
                        finished_at_unix_ms => erlang:system_time(millisecond)}),
                    {ok, #{state => Outcome}};
                false -> err(journal_limit_reached)
            end;
        {ok, #journal_entry{data = #{status := Outcome, attempt_id := Attempt, result := Result, receipt_ref := Receipt}}} ->
            {ok, #{state => Outcome}};
        {ok, _} -> err(journal_conflict);
        {error, not_found} -> err(journal_entry_missing)
    end.

%% Decide whether a lost attempt of a journaled step may be replaced
%% automatically: every open entry must be safe to run again.
recoverable(Options, T, #execution{result = #{intent := Intent}}) ->
    case journaled(Options, Intent) of
        false -> false;
        true -> lists:all(fun(#journal_entry{data = #{status := S, effect := Effect}}) ->
                    S =/= open orelse safe(Effect)
                end, loom_store:journal_entries(loom_services:store(Options), T#task.project_id, T#task.id))
    end;
recoverable(_, _, _) -> false.

%% Authorized read of one step's entries, for the SDK, HTTP and dashboard.
list(Instance, Context, #{workflow_id := WorkflowId, step_id := StepId}) ->
    Options = loom_instance:options(Instance),
    case loom_workflow:lookup(Options, Context, WorkflowId) of
        {ok, P} ->
            case loom_authorization:check(Options, read, Context, #{workflow_id => WorkflowId}) of
                ok ->
                    W = loom_workflow:metadata(P),
                    case maps:find(StepId, maps:get(task_ids, W)) of
                        {ok, TaskId} ->
                            Rows = loom_store:journal_entries(loom_services:store(Options), WorkflowId, TaskId),
                            {ok, #{schema_version => 1, workflow_id => WorkflowId, step_id => StepId,
                                entries => [projection(R) || R <- Rows]}};
                        error -> err(not_found)
                    end;
                Error -> Error
            end;
        Error -> Error
    end;
list(_, _, _) -> err(invalid_request).

projection(#journal_entry{data = D}) ->
    maps:with([key, kind, effect, status, attempt_id, generation, began_at_unix_ms,
        finished_at_unix_ms, result, receipt_ref, reused_count], D).

%% The attempt must be the step's live running attempt under an active run.
current(Store, Options, #{workflow_id := W, task_id := T, attempt_id := A, generation := G} = Envelope) ->
    case {journaled(Options, Envelope), loom_store:get(Store, executions, A), loom_store:get(Store, projects, W)} of
        {true, {ok, E = #execution{project_id = W, task_id = T, status = running, attempt = G}}, {ok, #project{status = active}}} ->
            {ok, E};
        {false, _, _} -> err(journal_not_enabled);
        _ -> err(attempt_not_running)
    end;
current(_, _, _) -> err(invalid_request).

journaled(Options, #{operation := Name, operation_version := Version}) ->
    maps:get(journaled, maps:get({Name, Version}, maps:get(operations, Options, #{}), #{}), false) =:= true;
journaled(_, _) -> false.

safe(read_only) -> true;
safe(idempotent_mutation) -> true;
safe(_) -> false.

entries(Store, #{workflow_id := W, task_id := T}) -> loom_store:journal_entries(Store, W, T).
id(#{workflow_id := W, task_id := T}, Key) -> {W, T, Key}.
put(Store, Id, D) -> ok = loom_store:put(Store, journal_entries, #journal_entry{id = Id, data = D}).

valid_key(K) -> is_binary(K) andalso byte_size(K) > 0 andalso byte_size(K) =< 256
    andalso unicode:characters_to_binary(K, utf8, utf8) =:= K.

digest(Input) ->
    case bounded(Input) of
        {ok, _} -> loom_protocol:digest(payload, #{schema_version => 1, value => Input});
        Error -> Error
    end.

bounded(Value) ->
    case loom_protocol:digest(payload, #{schema_version => 1, value => Value}) of
        {ok, _} ->
            Size = value_size(Value),
            case Size =< ?MAX_VALUE_BYTES of true -> {ok, Size}; false -> err(journal_value_too_large) end;
        _ -> err(invalid_request)
    end.

value_size(Value) -> iolist_size(json:encode(Value, fun(V, Enc) -> json:encode_value(V, Enc) end)).

err(Code) -> loom_workflow:error_result(Code).
