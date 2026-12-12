%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Version 1 native contracts. Pure validation, never authorization or dispatch.
%% Schema keys/enums are fixed atoms; opaque input/output objects use binary keys.
-module(loom_protocol).

%% The longest a run may last, a step wait or sleep: a year (loom_journal's MAX_PAUSE_MS).
-define(MAX_WAIT_MS, 31536000000).
-export([labels/1]).
%% Condition shapes for the authoring schema (loom_condition).
-export([condition_descriptor/0, group_descriptor/0]).
-export([validate/2, validate_definition/2, validate_result/2, digest/2, definition_descriptor/0, step_descriptor/1]).

%% Shared structural source for the workflow authoring wire contract.
definition_descriptor() -> schema(definition).
step_descriptor(operation) -> object(#{id => id, kind => {enum, [operation]},
    dependencies => {list, id, 0, 256}, operation => id, operation_version => id, input => json,
    repair => {optional, object(#{group_id => id, evidence_step => id,
        max_repairs => {integer, 0, 32}, max_no_progress => {integer, 1, 32}})},
    retry => {optional, retry_schema()},
    %% A completed attempt's output must satisfy this schema (the input_schema
    %% subset, loom_input_schema); otherwise the attempt fails, retryably.
    output_schema => {optional, json},
    %% Saga undo (loom_saga): when the run ends failed, cancelled or rejected after
    %% this step completed, a compensation run calls this operation, newest first.
    compensate => {optional, object(#{operation => id, operation_version => id,
        input => {optional, json}, retry => {optional, retry_schema()}})},
    run_if => {optional, run_if()},
    %% Bound each attempt from dispatch: a remote attempt not claimed in time fails
    %% as not started; a running one is handled as a lost worker.
    timeout_ms => {optional, {integer, 1, 86400000}},
    %% Remote worker placement: labels a worker must have, and labels it should.
    placement => {optional, object(#{require => {optional, labels}, prefer => {optional, labels}})},
    %% Shared rate limits (loom_rate_limit): each attempt takes `units` (default 1)
    %% from the instance limiter's bucket for `key` (a path into the run input).
    rate_limits => {optional, {list, object(#{limiter => id, key => {optional, {list, {text, 256}, 0, 16}},
        units => {optional, {integer, 1, 1000000000}}}), 1, 8}},
    %% Circuit breaker (loom_circuit_breaker): while the instance's breaker of this
    %% name is open, attempts wait at dispatch (or fail, `when_open => fail`).
    circuit_breaker => {optional, id},
    %% Cross-run cache (loom_step_cache): reuse a recent result for the same input,
    %% or the values at `key` paths in it, for `ttl_ms`. read_only/billable only.
    cache => {optional, object(#{ttl_ms => {integer, 1000, 2592000000},
        key => {optional, {list, {list, {text, 256}, 1, 16}, 1, 16}}, name => {optional, id}})},
    %% Child definitions a journaled operation may start at runtime by name.
    spawn => {optional, object(#{max_children => {integer, 1, 64},
        definitions => {list, object(#{name => id, definition => definition}), 1, 16}})}});
%% Run a workflow another team exposes, in its scope (loom_service_call).
%% `input_from` maps callee input fields to paths into this step's input.
step_descriptor(service) -> object(#{id => id, kind => {enum, [service]},
    dependencies => {list, id, 0, 256}, service => id, input => {optional, json},
    input_from => {optional, json}, run_if => {optional, run_if()}});
step_descriptor(gate) -> object(#{id => id, kind => {enum, [gate]},
    dependencies => {list, id, 0, 256}, policy => id, run_if => {optional, run_if()}});
step_descriptor(child) -> object(#{id => id, kind => {enum, [child]},
    dependencies => {list, id, 0, 256}, definition => definition, input => json,
    run_if => {optional, run_if()}});
%% Fan-out: one child run of `definition` per item of a list in a direct
%% dependency's output, at most `max_items`; the step joins them in order.
step_descriptor(map) -> object(#{id => id, kind => {enum, [map]},
    dependencies => {list, id, 0, 256},
    over => object(#{step => id, path => {list, {text, 256}, 0, 16}}),
    definition => definition, input => {optional, json},
    max_items => {integer, 1, 64},
    on_item_failure => {optional, {enum, [fail, continue]}},
    run_if => {optional, run_if()}});
%% `signal_schema` (the input_schema subset): a signal whose value does not
%% satisfy it is refused (signal_schema_mismatch) instead of waking the step.
step_descriptor(wait) -> object(#{id => id, kind => {enum, [wait]},
    dependencies => {list, id, 0, 256}, signal_name => id,
    timeout_ms => {integer, 1, ?MAX_WAIT_MS}, signal_schema => {optional, json},
    on_timeout => {optional, {enum, [fail, continue]}}, run_if => {optional, run_if()}});
step_descriptor(sleep) -> object(#{id => id, kind => {enum, [sleep]},
    dependencies => {list, id, 0, 256}, duration_ms => {integer, 1, ?MAX_WAIT_MS},
    run_if => {optional, run_if()}});
step_descriptor(loop) ->
    Op = object(#{operation => id, operation_version => id, input => json}),
    object(#{id => {text, 128}, kind => {enum, [loop]},
        dependencies => {list, id, 0, 256}, generate => Op, verify => Op,
        max_iterations => {integer, 1, 32}, max_no_progress => {integer, 1, 32}}).

retry_schema() -> object(#{max_attempts => {integer, 2, 100},
    initial_delay_ms => {optional, {integer, 0, 86400000}},
    backoff_factor => {optional, {integer, 1, 10}},
    max_delay_ms => {optional, {integer, 0, 86400000}}}).

%% A step runs only when one direct dependency's output, at a key path, satisfies
%% a condition (loom_condition). Otherwise it is skipped without any effect.
%% A condition on one dependency's output: a path and operator, or a group.
run_if() -> run_if.

%% Run flow control: per-key concurrency, throttling and debounce (loom_flow).
flow() -> object(#{key => {optional, {list, {text, 256}, 0, 16}},
    max_running => {optional, {integer, 1, 1000}},
    strategy => {optional, {enum, [queue, cancel_newest, cancel_in_progress]}},
    rate => {optional, object(#{limit => {integer, 1, 1000}, period_ms => {integer, 100, 86400000}})},
    debounce => {optional, object(#{wait_ms => {integer, 1, 86400000},
        max_wait_ms => {optional, {integer, 1, ?MAX_WAIT_MS}}})},
    max_queued => {optional, {integer, 1, 1000}}}).

%% A path and operator, or an `any_of` / `all_of` group of these (loom_condition).
event_filter() -> condition.
group_fields() -> #{any_of => {optional, {list, condition, 1, 8}}, all_of => {optional, {list, condition, 1, 8}}}.
condition_descriptor() -> object(condition_fields()).
group_descriptor() -> object(group_fields()).

%% A key path and exactly one operator (see loom_condition for their meaning).
condition_fields() -> #{path => {list, {text, 256}, 0, 16},
    equals => {optional, json}, not_equals => {optional, json},
    in => {optional, {list, json, 1, 32}}, not_in => {optional, {list, json, 1, 32}},
    gt => {optional, json}, gte => {optional, json}, lt => {optional, json}, lte => {optional, json},
    exists => {optional, json}, contains => {optional, json},
    starts_with => {optional, {text, 1024}}}.

%% Run search conditions read a run's metadata or input (loom_query).
search_valid(Value) ->
    Where = maps:get(where, Value, []),
    conditions_valid(Where, [where]),
    lists:foreach(fun({N, C}) ->
        require(lists:all(fun(#{path := Path}) ->
            length(Path) >= 2 andalso lists:member(hd(Path), [<<"metadata">>, <<"input">>])
        end, loom_condition:leaves(C)), [where, N - 1], invalid_search_path)
    end, lists:enumerate(Where)).

%% Each condition of a list names exactly one operator with a fitting operand.
conditions_valid(Conditions, Path) ->
    lists:foreach(fun({N, C}) ->
        case loom_condition:valid(C) of
            ok -> ok;
            {error, Reason} -> invalid(Path ++ [N - 1], Reason)
        end
    end, lists:enumerate(Conditions)).

-define(MAX_BYTES, 1048576).
-define(MAX_NODES, 16384).
-define(MAX_DEPTH, 24).
-define(MAX_INTEGER, 9007199254740991).

-spec validate(atom(), term()) -> {ok, map()} | {error, map()}.
validate(Type, Value) ->
    try
        Schema = schema(Type),
        %% Bound traversal before allocating encoded payloads or walking a graph.
        {Nodes, Bytes} = bounded(Value, 0, {?MAX_NODES, ?MAX_BYTES}),
        require(Nodes >= 0 andalso Bytes >= 0, [], payload_limit_exceeded),
        check(Schema, Value, []),
        require(iolist_size(json:encode(Value, fun canonical/2)) =< ?MAX_BYTES, [], payload_limit_exceeded),
        case Type of
            Bulk when Bulk =:= bulk_cancel; Bulk =:= bulk_retry ->
                Targets = maps:get(targets, Value),
                Ids = [maps:get(workflow_id, T) || T <- Targets],
                require(length(Ids) =:= length(lists:usort(Ids)), [targets], duplicate_workflow),
                require(byte_size(string:trim(maps:get(reason, Value))) > 0, [reason], required);
            Capacity when Capacity =:= set_capacity; Capacity =:= set_outstanding_capacity; Capacity =:= set_budget; Capacity =:= set_definition_pause; Capacity =:= set_worker_build; Capacity =:= set_rate_limit; Capacity =:= set_circuit_breaker; Capacity =:= recover_build -> require(byte_size(string:trim(maps:get(reason, Value))) > 0, [reason], required);
            create_event_trigger ->
                topology(maps:get(definition, Value)),
                conditions_valid(maps:get(filter, Value, []), [filter]),
                require(byte_size(string:trim(maps:get(reason, Value))) > 0, [reason], required);
            set_event_trigger -> require(byte_size(string:trim(maps:get(reason, Value))) > 0, [reason], required);
            publish_event -> require(iolist_size(json:encode(maps:get(payload, Value))) =< 65536, [payload], payload_limit_exceeded);
            create_schedule ->
                topology(maps:get(definition, Value)),
                case {maps:find(interval_ms, Value), maps:find(cron, Value), maps:find(once, Value)} of
                    %% One absolute instant: start_at_unix_ms is the run time.
                    {error, error, {ok, true}} ->
                        require(maps:get(timezone, Value) =:= <<"UTC">>, [timezone], once_requires_utc);
                    {{ok, Interval}, error, error} ->
                        require(maps:get(timezone, Value) =:= <<"UTC">>, [timezone], interval_requires_utc),
                        require(maps:get(misfire_grace_ms, Value) < Interval, [misfire_grace_ms], invalid_grace);
                    {error, {ok, Expression}, error} ->
                        Zone = loom_timezone:rules(maps:get(timezone, Value)),
                        require(element(1, Zone) =:= ok, [timezone], invalid_timezone),
                        Parsed = loom_cron:parse(Expression),
                        require(element(1, Parsed) =:= ok, [cron], invalid_cron),
                        require(maps:get(start_at_unix_ms, Value) =< loom_cron:max_time(), [start_at_unix_ms], invalid_cron_start),
                        require(loom_timezone:next(element(2, Parsed), maps:get(start_at_unix_ms, Value), element(2, Zone)) =/= null, [cron], exhausted_cron),
                        require(maps:get(misfire_grace_ms, Value) < 60000, [misfire_grace_ms], invalid_grace);
                    _ -> invalid([cron], choose_one_cadence)
                end,
                require(byte_size(string:trim(maps:get(reason, Value))) > 0, [reason], required);
            S when S =:= set_schedule; S =:= trigger_schedule ->
                require(byte_size(string:trim(maps:get(reason, Value))) > 0, [reason], required);
            backfill_schedule ->
                require(maps:get(start_at_unix_ms, Value) < maps:get(end_before_unix_ms, Value), [end_before_unix_ms], invalid_range),
                require(byte_size(string:trim(maps:get(reason, Value))) > 0, [reason], required);
            attempt_report ->
                require(maps:is_key(measurements, Value) orelse maps:is_key(attribution, Value), [], empty_report),
                require(byte_size(string:trim(maps:get(reason, Value))) > 0, [reason], required),
                require(iolist_size(json:encode(Value)) =< 8192, [], payload_limit_exceeded),
                case maps:find(measurements, Value) of
                    {ok, M} -> require(element(1, validate(measurement_report, M)) =:= ok, [measurements], invalid_measurements);
                    error -> ok
                end,
                case maps:find(attribution, Value) of
                    {ok, A} ->
                        Identities = maps:get(identities, A),
                        require((maps:get(status, A) =:= reported) =:= (Identities =/= []), [attribution], invalid_identities),
                        require(length(Identities) =:= length(lists:usort(Identities)), [attribution], duplicate_identity),
                        lists:foreach(fun(I) ->
                            require(byte_size(string:trim(maps:get(name, I))) > 0, [attribution], required)
                        end, Identities);
                    error -> ok
                end;
            measurement_report ->
                Counters = maps:get(counters, Value),
                unique_metric_names(Counters),
                require((maps:get(status, Value) =:= reported) =:= (Counters =/= []), [counters], invalid_counters);
            measurement_query -> unique_metric_names(maps:get(metrics, Value));
            definition -> topology(Value);
            submission ->
                topology(maps:get(definition, Value)),
                require(not (maps:is_key(start_at_unix_ms, Value) andalso maps:is_key(delay_ms, Value)),
                    [delay_ms], start_at_and_delay);
            workflow_list -> time_range(Value), list_cursor(Value), search_valid(Value);
            workflow_aggregate -> time_range(Value), search_valid(Value);
            rewind ->
                Corrected = [S || #{step_id := S} <- maps:get(step_inputs, Value, [])],
                require(length(Corrected) =:= length(lists:usort(Corrected)), [step_inputs], duplicate_step);
            resolve_step -> require(byte_size(string:trim(maps:get(reason, Value))) > 0, [reason], required);
            reschedule_timer ->
                require(byte_size(string:trim(maps:get(reason, Value))) > 0, [reason], required),
                require(maps:is_key(wake_at_unix_ms, Value) xor maps:is_key(delay_ms, Value), [wake_at_unix_ms], one_required);
            bulk_select ->
                time_range(maps:get(selection, Value)), search_valid(maps:get(selection, Value)),
                require(byte_size(string:trim(maps:get(reason, Value))) > 0, [reason], required);
            bulk_preview -> time_range(maps:get(selection, Value)), search_valid(maps:get(selection, Value));
            workflow_history ->
                From = maps:get(from_unix_ms, Value), Before = maps:get(before_unix_ms, Value),
                Width = maps:get(bucket_ms, Value),
                require(From < Before, [before_unix_ms], invalid_time_range),
                require((Before - From + Width - 1) div Width =< 120, [bucket_ms], bucket_limit_exceeded);
            _ -> ok
        end,
        {ok, Value}
    catch
        throw:{invalid, Path, Reason} -> error_map(Path, Reason)
    end.

%% A half-open creation cohort; supplying only one boundary is ambiguous.
unique_metric_names(Values) ->
    Names = [maps:get(name, V) || V <- Values],
    require(length(Names) =:= length(lists:usort(Names)), [metrics], duplicate_metric).

time_range(Value) ->
    case {maps:find(created_from_unix_ms, Value), maps:find(created_before_unix_ms, Value)} of
        {error, error} -> ok;
        {{ok, From}, {ok, Before}} -> require(From < Before, [created_before_unix_ms], invalid_time_range);
        _ -> require(false, [created_from_unix_ms], incomplete_time_range)
    end.

list_cursor(#{totals := false} = Value) ->
    %% One page, newest first, and nothing computed from the other runs.
    require(maps:get(order, Value, created_desc) =:= created_desc, [order], totals_required),
    [require(not maps:get(K, Value, false), [K], totals_required) || K <- [include_execution, include_usage]],
    require(maps:get(after_id, Value) =:= <<>>, [after_id], incompatible_cursor);
list_cursor(Value) ->
    case maps:get(order, Value, workflow_id) of
        workflow_id -> require(maps:get(cursor, Value, <<>>) =:= <<>>, [cursor], incompatible_cursor);
        created_desc -> require(maps:get(after_id, Value) =:= <<>>, [after_id], incompatible_cursor)
    end.

%% Correlate a result against the engine-owned envelope, including output bounds.
%% Receipt authenticity and current effect authority still belong to the host.
-spec validate_result(term(), term()) -> {ok, map()} | {error, map()}.
validate_result(Operation, Result) ->
    case {validate(operation, Operation), validate(result, Result)} of
        {{ok, _}, {ok, _}} ->
            Identity = [instance_id, scope, workflow_id, task_id, attempt_id,
                operation_id, generation, input_digest],
            Match = maps:with(Identity, Operation) =:= maps:with(Identity, Result),
            WithinLimit = iolist_size(json:encode(maps:get(output, Result), fun canonical/2))
                =< maps:get(max_output_bytes, Operation),
            NeedsReceipt = maps:get(outcome, Result) =:= completed andalso
                lists:member(maps:get(effect, Operation), [idempotent_mutation, uncertain_mutation]),
            case {Match, WithinLimit, NeedsReceipt andalso not maps:is_key(receipt_ref, Result)} of
                {false, _, _} -> error_map([], stale_or_mismatched_result);
                {_, false, _} -> error_map([output], output_limit_exceeded);
                {_, _, true} -> error_map([receipt_ref], required);
                _ -> {ok, Result}
            end;
        {{error, _} = Error, _} -> Error;
        {_, Error} -> Error
    end.

%% Registry entries are trusted operation name/version pairs. A schema-valid
%% model proposal is still not executable without this allowlist and host policy.
%% A registry map additionally lets the native check reject retry policies on
%% operations whose trusted effect class does not permit automatic retry.
-spec validate_definition(term(), [{binary(), binary()}] | map()) -> {ok, map()} | {error, map()}.
validate_definition(Value, Registry) when is_map(Registry) ->
    case validate_definition(Value, maps:keys(Registry)) of
        {ok, _} = Ok -> case loom_retry:check_definition(Value, Registry) of ok -> Ok; Error -> Error end;
        Error -> Error
    end;
validate_definition(Value, Registered) ->
    case validate(definition, Value) of
        {ok, _} ->
            case valid_registry(Registered) of
                false -> error_map([], invalid_registry);
                true ->
                    Unknown = [Id || {Id, Operation} <- loom_children:operations(Value),
                        not lists:member(Operation, Registered)],
                    case Unknown of
                        [] -> {ok, Value};
                        _ -> error_map([steps], {unregistered_operations, Unknown})
                    end
            end;
        Error -> Error
    end.

valid_registry([]) -> true;
valid_registry([{Name, Version} | Rest]) when is_binary(Name), is_binary(Version) ->
    valid_registry(Rest);
valid_registry(_) -> false.

%% Canonical native v1 JSON: keys sorted by UTF-8 bytes, no whitespace, OTP JSON
%% escaping/numeric encoding. The scheme is pinned and is NOT claimed to be JCS.
%% Callers namespace idempotency by trusted scope and command identity separately.
-spec digest(atom(), term()) -> {ok, binary()} | {error, map()}.
digest(Type, Value) ->
    case validate(Type, Value) of
        {ok, Validated} ->
            Encoded = json:encode(Validated, fun canonical/2),
            {ok, binary:encode_hex(crypto:hash(sha256,
                [<<"loom-native-v1:">>, atom_to_binary(Type), <<":">>, Encoded]), lowercase)};
        Error -> Error
    end.

canonical(Map, Encode) when is_map(Map) ->
    Pairs = [{key_binary(Key), Value} || {Key, Value} <- maps:to_list(Map)],
    json:encode_key_value_list(lists:keysort(1, Pairs), Encode);
canonical(Value, Encode) -> json:encode_value(Value, Encode).

key_binary(Key) when is_atom(Key) -> atom_to_binary(Key);
key_binary(Key) when is_binary(Key) -> Key.

schema(create_schedule) -> object(#{schema_version => version, command_id => id, schedule_id => id,
    definition => schema(definition), input => json, reason => {text, 4096},
    interval_ms => {optional, {integer, 1000, 31536000000}}, cron => {optional, {text, 256}},
    once => {optional, {enum, [true]}}, start_at_unix_ms => {integer, 1, ?MAX_INTEGER},
    overlap => {optional, {enum, [allow, forbid, buffer_one, cancel_other]}},
    timezone => {text, 128}, misfire => {enum, [skip, coalesce]},
    misfire_grace_ms => {integer, 0, 31535999999}, enabled => {enum, [true, false]}});
schema(set_schedule) -> object(#{schema_version => version, command_id => id, schedule_id => id,
    expected_revision => revision, enabled => {enum, [true, false]}, reason => {text, 4096}});
schema(trigger_schedule) -> object(#{schema_version => version, command_id => id, schedule_id => id,
    expected_revision => revision, reason => {text, 4096}});
%% Run every slot of the schedule in [start_at_unix_ms, end_before_unix_ms).
schema(backfill_schedule) -> object(#{schema_version => version, command_id => id, schedule_id => id,
    expected_revision => revision, start_at_unix_ms => {integer, 0, ?MAX_INTEGER},
    end_before_unix_ms => {integer, 1, ?MAX_INTEGER}, reason => {text, 4096}});
schema(schedule_get) -> object(#{schema_version => version, schedule_id => id});
schema(schedule_list) -> object(#{schema_version => version, after_id => {text, 256}, limit => {integer, 1, 100}});
schema(schedule_history) -> object(#{schema_version => version, schedule_id => id,
    after_sequence => revision, limit => {integer, 1, 100}});
schema(schedule_result) -> object(#{schema_version => version, command_id => id});
schema(payload) -> object(#{schema_version => version, value => json});
schema(workflow_get) -> object(#{schema_version => version, workflow_id => id});
schema(attention_query) -> object(#{schema_version => version,
    kind => {optional, {enum, [all, approval_needed, outcome_unknown, recovery_required, cleanup_unconfirmed, capacity_blocked, budget_blocked]}},
    limit => {integer, 1, 100}, cursor => {optional, {text, 1024}},
    scan_limit => {optional, {integer, 1, 10000}},
    attempt_scan_limit => {optional, {integer, 1, 10000}}});
schema(attempt_list) -> object(#{schema_version => version, workflow_id => id,
    include_waits => {optional, {enum, [true, false]}},
    limit => {integer, 1, 100}, cursor => {optional, {text, 1024}},
    attempt_scan_limit => {optional, {integer, 1, 10000}}});
schema(attempt_get) -> object(#{schema_version => version, workflow_id => id,
    step_id => id, attempt_id => id});
schema(attempt_report) -> object(#{schema_version => version, workflow_id => id,
    step_id => id, attempt_id => id, command_id => id, expected_revision => revision,
    reason => {text, 512}, measurements => {optional, schema(measurement_report)},
    attribution => {optional, object(#{status => {enum, [reported, unknown, not_applicable]},
        identities => {list, object(#{kind => metric_name, name => {text, 160},
            source => {optional, {text, 160}}}), 0, 8}})}});
schema(measurement_report) -> object(#{schema_version => version,
    status => {enum, [reported, not_applicable, unknown]},
    counters => {list, object(#{name => metric_name, unit => metric_name, value => {integer, 0, ?MAX_INTEGER}}), 0, 16}});
schema(measurement_query) -> object(#{schema_version => version, workflow_id => id,
    metrics => {list, object(#{name => metric_name, unit => metric_name}), 1, 16},
    attempt_scan_limit => {optional, {integer, 1, 10000}},
    include_contributors => {optional, {enum, [true, false]}},
    contributor_cursor => {optional, {text, 1024}},
    contributor_limit => {optional, {integer, 1, 100}}});
schema(child_run_query) -> schema(activity_query);
schema(span_query) -> schema(activity_query);
schema(activity_query) -> object(#{schema_version => version, workflow_id => id,
    step_id => id, attempt_id => id, after_sequence => revision, limit => {integer, 1, 64}});
schema(activity) -> object(#{schema_version => version, kind => {enum, [log, event]},
    level => {enum, [debug, info, warning, error]}, text => {text, 2048},
    metadata => {optional, json}});
%% `where`: up to 8 conditions on a run's metadata or input (loom_query).
schema(workflow_list) -> object(#{schema_version => version, name => {optional, id}, tag => {optional, {text, 64}}, worker_build => {optional, id}, after_id => {text, 256}, limit => {integer, 1, 100},
    where => {optional, {list, event_filter(), 1, 8}},
    include_execution => {optional, {enum, [true, false]}},
    execution_scan_limit => {optional, {integer, 1, 200000}},
    include_usage => {optional, {enum, [true, false]}},
    include_contributors => {optional, {enum, [true, false]}},
    contributor_cursor => {optional, {text, 1024}},
    contributor_limit => {optional, {integer, 1, 100}},
    attempt_scan_limit => {optional, {integer, 1, 200000}},
    order => {optional, {enum, [workflow_id, created_desc]}}, cursor => {optional, {text, 1024}},
    totals => {optional, {enum, [true, false]}},
    scan_limit => {optional, {integer, 1, 200000}},
    created_from_unix_ms => {optional, revision}, created_before_unix_ms => {optional, revision},
    search => {optional, {text, 256}}, status => {optional, {enum, [running, waiting_for_approval,
        paused, cancelling, completed, failed, rejected, cancelled, suspended, held]}}});
schema(workflow_aggregate) ->
    {object, Fields} = schema(workflow_list),
    object((maps:without([after_id, limit, order, cursor, totals], Fields))#{
        created_from_unix_ms => revision, created_before_unix_ms => revision});
schema(budget_query) -> object(#{schema_version => version});
%% Pause new top-level runs of one definition name within the caller's scope.
schema(set_definition_pause) -> object(#{schema_version => version, command_id => id,
    name => id, expected_revision => revision, paused => {enum, [true, false]}, reason => {text, 4096},
    mode => {optional, {enum, [hold, reject]}}, max_held => {optional, {integer, 1, 10000}},
    max_hold_ms => {optional, {integer, 1000, ?MAX_WAIT_MS}},
    release_per_second => {optional, {integer, 1, 1000}}});
schema(definition_pause_query) -> object(#{schema_version => version, name => id});
%% The worker build new runs of the caller's scope are pinned to (null: none).
schema(set_worker_build) -> object(#{schema_version => version, command_id => id,
    expected_revision => revision, current => build_id, reason => {text, 4096},
    %% Gradual rollout: a share of new pinned runs takes `build` (null ends it).
    ramp => {optional, ramp}});
schema(worker_build_query) -> object(#{schema_version => version});
%% Keyed durable state (loom_memory): one key of a named store.
schema(memory_query) -> object(#{schema_version => version, store => id, key => id});
schema(put_memory) -> object(#{schema_version => version, store => id, key => id, value => json,
    expected_revision => {optional, revision}, ttl_ms => {optional, {integer, 1000, 315360000000}}});
schema(memory_list) -> object(#{schema_version => version, store => id, prefix => {optional, {text, 256}},
    'after' => {optional, {text, 256}}, limit => {optional, {integer, 1, 100}}});
schema(delete_memory) -> object(#{schema_version => version, store => id, key => id,
    expected_revision => {optional, revision}});
%% Add, change or remove one shared rate limiter (loom_rate_limit).
schema(set_rate_limit) -> object(#{schema_version => version, command_id => id,
    expected_revision => revision, limiter => id, reason => {text, 4096},
    limit => {optional, {integer, 1, 1000000000}}, period_ms => {optional, {integer, 1000, 86400000}},
    partition => {optional, {enum, [instance, tenant]}}, max_keys => {optional, {integer, 1, 4096}},
    remove => {optional, {enum, [true, false]}}});
schema(rate_limit_result) -> object(#{schema_version => version, command_id => id});
%% Force one circuit breaker open or closed, or return it to automatic (loom_circuit_breaker).
schema(set_circuit_breaker) -> object(#{schema_version => version, command_id => id,
    circuit_breaker => id, state => {enum, [open, closed, auto]}, reason => {text, 4096}});
schema(circuit_breaker_result) -> object(#{schema_version => version, command_id => id});
%% A query answered by the code of a running step (loom_run_query).
schema(run_query) -> object(#{schema_version => version, workflow_id => id, name => id,
    args => {optional, json}, timeout_ms => {optional, {integer, 100, 30000}}});
%% Message the active run of a key, or start it (loom_message_start). The
%% submission is validated by the submit itself.
schema(message_with_start) -> object(#{schema_version => version, key => id, message_id => id, value => json});
schema(worker_build_result) -> object(#{schema_version => version, command_id => id});
%% Event triggers: publishing an event starts one run per enabled matching trigger.
schema(create_event_trigger) -> object(#{schema_version => version, command_id => id, trigger_id => id,
    event_type => id, definition => schema(definition), input => json,
    filter => {optional, {list, event_filter(), 0, 8}}, enabled => {enum, [true, false]}, reason => {text, 4096},
    %% Collect matching events and start one run per batch (loom_event_batch).
    batch => {optional, object(#{max_size => {integer, 1, 100}, timeout_ms => {integer, 1000, 3600000},
        key => {optional, {list, {text, 256}, 1, 16}}})}});
schema(set_event_trigger) -> object(#{schema_version => version, command_id => id, trigger_id => id,
    expected_revision => revision, enabled => {enum, [true, false]}, reason => {text, 4096}});
schema(event_trigger_query) -> object(#{schema_version => version, trigger_id => id});
schema(event_trigger_list) -> object(#{schema_version => version});
schema(publish_event) -> object(#{schema_version => version, event_id => id, type => id, payload => json});
%% Synchronous request to a journaled step waiting in code; the reply is its response.
schema(workflow_request) -> object(#{schema_version => version, request_id => id, workflow_id => id,
    step_id => id, name => id, value => json, timeout_ms => {integer, 1, 60000}});
schema(budget_result) -> object(#{schema_version => version, command_id => id});
schema(set_budget) -> object(#{schema_version => version, command_id => id,
    expected_revision => revision, budget_microunits => budget_limit, reason => {text, 4096}});
schema(outstanding_capacity_query) -> object(#{schema_version => version});
schema(outstanding_capacity_result) -> object(#{schema_version => version, command_id => id});
schema(set_outstanding_capacity) -> object(#{schema_version => version, command_id => id,
    expected_revision => revision, max_outstanding => outstanding_limit, reason => {text, 4096}});
schema(capacity_query) -> object(#{schema_version => version});
schema(capacity_result) -> object(#{schema_version => version, command_id => id});
schema(set_capacity) -> object(#{schema_version => version, command_id => id,
    expected_revision => revision, max_workers => {integer, 0, 1024}, reason => {text, 4096}});
schema(telemetry_query) -> object(#{schema_version => version});
schema(service_resources) -> object(#{schema_version => version});
schema(resource_snapshot) -> object(#{schema_version => version, observed_at_unix_ms => revision,
    services => {list, object(#{scope => scope_schema(), application_name => id, environment => id}), 0, 64},
    workflows => {list, object(#{scope => scope_schema(), registry_id => id, name => id,
        definition_version => id, policy_version => id, definition_digest => digest,
        observed_at_unix_ms => {optional, revision}, input_schema => {optional, json},
        description => {optional, {text, 2048}},
        step_count => {optional, {integer, 0, 256}}, gate_count => {optional, {integer, 0, 256}},
        operations => {list, object(#{name => id, version => id}), 0, 256},
        policy_refs => {list, id, 0, 32}, run_ids => {list, id, 0, 16}}), 0, 64},
    sandboxes => {list, object(#{scope => scope_schema(), sandbox_id => id, provider => id,
        workflow_id => id, step_id => id, attempt_id => id,
        display_name => {optional, {text, 256}}, region => {optional, id},
        cpu_millicores => {optional, {integer, 0, 9007199254740991}},
        memory_bytes => {optional, {integer, 0, 9007199254740991}},
        created_at_unix_ms => {optional, revision},
        observed_at_unix_ms => {optional, revision},
        state => {enum, [pending, running, stopped, failed, unknown]},
        cleanup => {enum, [not_requested, requested, confirmed, unknown]}}), 0, 64}});
schema(executor_list) -> object(#{schema_version => version});
schema(executor_snapshot) -> object(#{schema_version => version, observed_at_unix_ms => revision,
    executors => {list, object(#{executor_id => id, name => id, scope => scope_schema(),
        health => {enum, [healthy, degraded, unhealthy, unknown]},
        observed_at_unix_ms => {optional, revision},
        connectivity => {optional, {enum, [connected, disconnected, unknown]}},
        eligible_operations => {optional, {list, object(#{name => id, version => id}), 0, 64}},
        capabilities => {optional, {list, id, 0, 32}},
        active => {optional, revision}, max_concurrency => {optional, revision}}), 0, 128}});
schema(workflow_history) ->
    {object, Fields} = schema(workflow_list),
    object((maps:with([schema_version, search, status, scan_limit], Fields))#{
        from_unix_ms => revision, before_unix_ms => revision,
        bucket_ms => {integer, 1, 9007199254740991}});
schema(session_query) -> object(#{schema_version => version,
    session => {optional, session_schema()}, cursor => {text, 1024},
    limit => {integer, 1, 100}, scan_limit => {optional, {integer, 1, 10000}}});
schema(context) -> object(#{schema_version => version,
    scope => scope_schema(), actor => object(#{id => id, authority_ref => id})});
schema(definition) -> object(#{schema_version => version, name => id,
    %% What the workflow does and what input it takes, for people and agents
    %% (tool interfaces publish both); submissions must satisfy input_schema.
    description => {optional, {text, 2048}},
    input_schema => {optional, json},
    %% Messages sent to a run's inbox must satisfy it (message_schema_mismatch).
    message_schema => {optional, json},
    admission_policy => {optional, {enum, [fail, suspend]}},
    flow => {optional, flow()},
    sticky => {optional, {enum, [soft, hard]}},
    %% Worker versioning: `pinned` (default) keeps a run on the worker build that
    %% was current at its submission; `auto_upgrade` follows the current build.
    versioning => {optional, {enum, [pinned, auto_upgrade]}},
    %% A definition whose run starts when a run of this definition fails.
    on_failure => {optional, definition},
    %% Cancel a run when an event whose payload matches values from its input is published.
    %% `filter` adds conditions on the event payload alone, such as a status `in` a list.
    cancel_on => {optional, {list, object(#{event_type => id,
        match => {optional, {list, object(#{event => {list, {text, 256}, 1, 16},
            input => {list, {text, 256}, 1, 16}}), 1, 8}},
        filter => {optional, {list, event_filter(), 1, 8}}}), 1, 8}},
    definition_version => id, policy_version => id,
    limits => limits_schema(), steps => {list, step, 1, 256}});
schema(submission) -> object(#{schema_version => version, command_id => id,
    host_run_id => id, definition => schema(definition), input => json,
    session => {optional, session_schema()},
    priority => {optional, {enum, [low, normal, high, critical]}},
    %% Labels for finding runs: at most 16, filterable when listing.
    tags => {optional, {list, {text, 64}, 1, 16}},
    %% A run still waiting to start (held by flow control or a definition pause)
    %% this long after submission is cancelled as expired. At most 30 days.
    ttl_ms => {optional, {integer, 1000, 2592000000}},
    %% The command ID deduplicates only this long after its run was created; a
    %% later submission under it starts a new run. At most a year.
    idempotency_window_ms => {optional, {integer, 1000, 31536000000}},
    %% Start later (loom_delay): at an absolute instant or after a delay from
    %% submission, at most a year; not both.
    start_at_unix_ms => {optional, {integer, 0, ?MAX_INTEGER}},
    delay_ms => {optional, {integer, 1, 31536000000}},
    parent_run => {optional, object(#{workflow_id => id, step_id => id, attempt_id => id,
        span_id => {optional, id}})},
    %% Pause by itself at these points (loom_breakpoint).
    breakpoints => {optional, breakpoints}});
%% A score for a run (loom_score), from outside it; `score_id` deduplicates.
schema(score_run) -> object(#{schema_version => version, workflow_id => id, score_id => id, name => id,
    value => number, comment => {optional, {text, 1024}}});
schema(score_summary) -> object(#{schema_version => version, workflow => {optional, id},
    worker_build => {optional, id}, name => {optional, id}});
%% Replace a live run's breakpoints (loom_breakpoint); [] clears them.
schema(set_breakpoints) -> object(#{schema_version => version, command_id => id, workflow_id => id,
    expected_revision => {optional, revision}, breakpoints => breakpoints});
schema(question_answer) -> object(#{schema_version => version, command_id => id,
    workflow_id => id, expected_revision => revision, question_id => id,
    question_revision => revision, answer => json});
%% Run a recorded run's definition again, with its input or a new one.
schema(replay) -> object(#{schema_version => version, command_id => id, workflow_id => id,
    host_run_id => {optional, id}, input => {optional, json}});
%% A message for a run's inbox (loom_inbox); the message ID makes a resend harmless.
schema(message) -> object(#{schema_version => version, workflow_id => id, message_id => id, value => json});
%% Run a finished run again from one step, reusing the others' results.
schema(rewind) -> object(#{schema_version => version, command_id => id, workflow_id => id,
    step_id => id, host_run_id => {optional, id}, journal => {optional, {enum, [reuse, fresh]}},
    %% Fork a run that is still active (loom_rewind): the original keeps running.
    allow_active => {optional, {enum, [true, false]}},
    %% Corrected inputs for steps that run again (each also reruns with its dependents).
    step_inputs => {optional, {list, object(#{step_id => id, input => json}), 1, 32}}});
%% `wait_ms`: hold the signal until its step waits for it, up to a minute
%% (loom_project_coordinator). `wait_key`: the journaled wait it is for.
schema(signal) -> object(#{schema_version => version, command_id => id,
    workflow_id => id, expected_revision => revision, step_id => id, signal_name => id, value => json,
    wait_ms => {optional, {integer, 0, 60000}}, wait_key => {optional, id}});
schema(gate_decision) -> object(#{schema_version => version, command_id => id,
    workflow_id => id, expected_revision => revision, gate_id => id,
    candidate_digest => digest, evidence_digest => digest, policy_version => id,
    decision => {enum, [approve, reject]}, receipt_ref => id});
schema(bulk_result) -> object(#{schema_version => version, command_id => id});
schema(bulk_retry) -> object(#{schema_version => version, command_id => id,
    reason => {text, 4096}, targets => {list,
        object(#{workflow_id => id, expected_revision => revision, step_id => id, attempt_id => id}), 1, 20}});
%% Bad-deploy recovery (loom_bulk): rewind finished runs that ran steps on
%% `bad_build`, from their first such step, rerunning every step it ran.
schema(recover_build) -> object(#{schema_version => version, command_id => id,
    bad_build => id, reason => {text, 4096},
    statuses => {optional, {list, {enum, [failed, completed, cancelled, rejected]}, 1, 4}},
    workflow_ids => {optional, {list, id, 1, 100}},
    journal => {optional, {enum, [reuse, fresh]}},
    limit => {optional, {integer, 1, 100}}});
%% Bulk action on the runs a search selects (loom_bulk): the first `limit`
%% eligible matches, newest first, are fixed when the command is first accepted.
schema(bulk_select) -> object(#{schema_version => version, command_id => id, reason => {text, 4096},
    operation => {enum, [cancel, pause, unpause, resume, retry, rewind, message]},
    selection => selection_schema(), limit => {optional, {integer, 1, 1000}},
    step_id => {optional, id}, journal => {optional, {enum, [reuse, fresh]}},
    value => {optional, json}});
%% What a `bulk_select` with this operation and selection would act on; no effect.
schema(bulk_preview) -> object(#{schema_version => version,
    operation => {enum, [cancel, pause, unpause, resume, retry, rewind, message]},
    selection => selection_schema(), limit => {optional, {integer, 1, 1000}}});
schema(bulk_cancel) -> object(#{schema_version => version, command_id => id,
    reason => {text, 4096}, targets => {list,
        object(#{workflow_id => id, expected_revision => revision}), 1, 20}});
schema(cancel) -> object(#{schema_version => version, command_id => id,
    workflow_id => id, expected_revision => revision, reason => {text, 4096}});
%% Pause one active run (loom_journal: its next journaled call yields; no new
%% attempt starts) and unpause it. `expected_revision` is optional.
schema(pause) -> object(#{schema_version => version, command_id => id,
    workflow_id => id, expected_revision => {optional, revision}, reason => {text, 4096}});
schema(unpause) -> schema(pause);
%% The answer to a question a journaled step asked (Loom.Journal.ask); `key`
%% names the question when the step asked more than once.
schema(answer) -> object(#{schema_version => version, command_id => id, workflow_id => id,
    expected_revision => {optional, revision}, step_id => id, key => {optional, id}, answer => json});
%% An operator completes (with an output) or skips a step that waits with no
%% attempt running (loom_task): its dependents proceed. In a suspended run, an
%% operator states the outcome of a step whose attempt is uncertain: completed
%% or failed (loom_reconciler:resolve/5). `expected_revision` is optional.
schema(resolve_step) -> object(#{schema_version => version, command_id => id,
    workflow_id => id, expected_revision => {optional, revision}, step_id => id,
    outcome => {enum, [completed, skipped, failed]}, output => {optional, json}, reason => {text, 4096}});
%% An operator moves the timer of a step that sleeps or waits (loom_task): its
%% wake time, or its wait's timeout. Exactly one of `wake_at_unix_ms` and `delay_ms`.
schema(reschedule_timer) -> object(#{schema_version => version, command_id => id,
    workflow_id => id, expected_revision => {optional, revision}, step_id => id,
    wake_at_unix_ms => {optional, {integer, 0, ?MAX_INTEGER}}, delay_ms => {optional, {integer, 0, 31536000000}},
    reason => {text, 4096}});
schema(schedule_retry) ->
    {object, Fields} = schema(retry),
    object(Fields#{not_before_unix_ms => {integer, 1, ?MAX_INTEGER}});
schema(cancel_retry) -> object(#{schema_version => version, command_id => id,
    workflow_id => id, expected_revision => revision, schedule_command_id => id});
schema(retry) -> schema(reconcile);
schema(resume) -> object(#{schema_version => version, command_id => id, workflow_id => id, expected_revision => revision});
schema(cancel_effect) -> schema(reconcile);
schema(correct_usage) ->
    {object, Fields} = schema(reconcile),
    object(Fields#{expected_usage_microunits => {integer, 0, ?MAX_INTEGER},
        usage_microunits => {integer, 0, ?MAX_INTEGER}, receipt_ref => id, reason => {text, 512}});
schema(reconcile) -> object(#{schema_version => version, command_id => id,
    workflow_id => id, expected_revision => revision, step_id => id, attempt_id => id});
schema(discovery_query) -> object(#{schema_version => version, cursor => {text, 1024}, limit => {integer, 1, 100},
    search => {optional, {text, 256}}, type => {optional, {text, 256}},
    scan_limit => {optional, {integer, 1, 10000}}, event_scan_limit => {optional, {integer, 1, 10000}}});
schema(query) -> object(#{schema_version => version,
    workflow_id => id, after_sequence => revision, limit => {integer, 1, 500},
    types => {optional, {list, id, 1, 16}}});
schema(operation) -> object(#{schema_version => version, instance_id => id,
    loop => {optional, object(#{loop_id => id, iteration => {integer, 1, 32},
        max_iterations => {integer, 1, 32}, phase => {enum, [generate, verify]}})},
    traceparent => {optional, traceparent},
    scope => scope_schema(), workflow_id => id, task_id => id, attempt_id => id,
    operation_id => id, operation => id, operation_version => id,
    generation => {integer, 1, ?MAX_INTEGER}, input_digest => digest,
    deadline_unix_ms => {integer, 1, ?MAX_INTEGER}, input => json,
    effect => {enum, [read_only, billable, idempotent_mutation, uncertain_mutation]},
    max_output_bytes => {integer, 1, ?MAX_BYTES},
    repair => {optional, object(#{group_id => id, evidence_attempt_id => id, candidate_digest => digest,
        progress_digest => digest, receipt_ref => id})},
    retry_of => {optional, object(#{attempt_id => id, operation_id => id, generation => {integer, 1, ?MAX_INTEGER}, receipt_ref => id})},
    %% The schedule slot a scheduled, manual or backfilled run serves.
    schedule => {optional, object(#{schedule_id => id, occurrence_id => id, kind => {enum, [scheduled, manual, backfill]},
        scheduled_for_unix_ms => {optional, {integer, 0, ?MAX_INTEGER}}})},
    budget => {optional, object(#{reserved_microunits => {integer, 0, ?MAX_INTEGER}})}});
schema(result) -> object(#{schema_version => version, instance_id => id,
    scope => scope_schema(), workflow_id => id, task_id => id, attempt_id => id,
    operation_id => id, generation => {integer, 1, ?MAX_INTEGER}, input_digest => digest,
    outcome => {enum, [running, completed, failed, cancelled, safely_retryable, uncertain, yielded]},
    progress => {optional, object(#{candidate_digest => digest, progress_digest => digest, decision => {enum, [repair, satisfied]}})},
    output => json, receipt_ref => {optional, id}, remote_ref => {optional, id}, usage_microunits => {optional, {integer, 0, ?MAX_INTEGER}},
    retryable => {optional, {enum, [true, false]}},
    retry_after_ms => {optional, {integer, 0, 86400000}}});
schema(event) -> object(#{schema_version => version, instance_id => id,
    scope => scope_schema(), workflow_id => id, sequence => {integer, 1, ?MAX_INTEGER},
    workflow_revision => revision, type => id,
    at_unix_ms => {integer, 1, ?MAX_INTEGER}, data => json});
schema(_) -> invalid([], unknown_contract).

session_schema() -> object(#{namespace => id, id => id}).
scope_schema() -> object(#{application => id, tenant => id, resource => id}).
%% A bulk selection: the run list filters (loom_query), at least one of them.
selection_schema() ->
    {object, Fields} = schema(workflow_list),
    object(maps:with([status, name, tag, search, where, worker_build,
        created_from_unix_ms, created_before_unix_ms, scan_limit], Fields)).
limits_schema() -> object(#{max_steps => {integer, 1, 1024},
    max_tokens => {optional, {integer, 0, ?MAX_INTEGER}},
    max_attempts => {integer, 1, 100}, max_duration_ms => {integer, 1, ?MAX_WAIT_MS},
    max_output_bytes => {integer, 1, ?MAX_BYTES},
    max_cost_microunits => {integer, 0, ?MAX_INTEGER}}).
object(Fields) -> {object, Fields}.

check({object, Fields}, Value, Path) when is_map(Value) ->
    require(lists:all(fun(Key) -> maps:is_key(Key, Fields) end, maps:keys(Value)), Path, unknown_field),
    lists:foreach(fun({Key, Descriptor}) ->
        case {maps:find(Key, Value), Descriptor} of
            {error, {optional, _}} -> ok;
            {error, _} -> invalid(Path ++ [Key], required);
            {{ok, Field}, {optional, Kind}} -> check(Kind, Field, Path ++ [Key]);
            {{ok, Field}, Kind} -> check(Kind, Field, Path ++ [Key])
        end
    end, lists:sort(maps:to_list(Fields)));
check(condition, Value, Path) when is_map(Value), (is_map_key(any_of, Value) orelse is_map_key(all_of, Value)) ->
    check(object(group_fields()), Value, Path);
check(condition, Value, Path) -> check(object(condition_fields()), Value, Path);
check(run_if, Value, Path) when is_map(Value), (is_map_key(any_of, Value) orelse is_map_key(all_of, Value)) ->
    check(object((group_fields())#{step => id}), Value, Path);
check(run_if, Value, Path) -> check(object(maps:merge(#{step => id}, condition_fields())), Value, Path);
check(traceparent, Value, Path) -> require(loom_trace:valid(Value), Path, invalid_traceparent);
check(version, Value, Path) -> require(Value =:= 1, Path, unsupported_version);
check(metric_name, Value, Path) ->
    check({text, 64}, Value, Path),
    require(byte_size(Value) > 0 andalso lists:all(fun(C) ->
        (C >= $a andalso C =< $z) orelse (C >= $0 andalso C =< $9) orelse lists:member(C, "._-")
    end, binary_to_list(Value)), Path, invalid_metric_name);
check(id, Value, Path) ->
    check({text, 256}, Value, Path),
    require(byte_size(Value) > 0, Path, empty_id);
check(digest, Value, Path) ->
    require(is_binary(Value) andalso byte_size(Value) =:= 64, Path, invalid_digest),
    require(lists:all(fun(C) -> (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) end,
        binary_to_list(Value)), Path, invalid_digest);
check({text, Max}, Value, Path) ->
    require(is_binary(Value) andalso byte_size(Value) =< Max, Path, invalid_text),
    require(unicode:characters_to_binary(Value, utf8, utf8) =:= Value, Path, invalid_utf8);
check(breakpoints, Value, Path) ->
    check({list, object(#{step_id => id, key_prefix => {optional, {text, 256}}}), 0, 16}, Value, Path);
check(ramp, null, _) -> ok;
check(ramp, Value, Path) ->
    check(object(#{build => id, percent => {integer, 1, 99},
        rollback => {optional, object(#{min_runs => {optional, {integer, 1, 10000}},
            max_failure_percent => {optional, {integer, 1, 100}},
            %% Roll back when the ramp's runs score low (loom_score).
            score => {optional, object(#{name => id, min_scores => {integer, 1, 10000}, below => number})}})}}),
        Value, Path);
check(build_id, null, _) -> ok;
check(build_id, Value, Path) -> check(id, Value, Path);
check(budget_limit, null, _) -> ok;
check(budget_limit, Value, Path) -> check({integer, 0, ?MAX_INTEGER}, Value, Path);
check(outstanding_limit, null, _) -> ok;
check(outstanding_limit, Value, Path) -> check({integer, 0, 1000000}, Value, Path);
check(revision, Value, Path) -> check({integer, 0, ?MAX_INTEGER}, Value, Path);
%% A finite JSON number (integer or float) within [-1e15, 1e15].
check(number, Value, Path) ->
    require((is_integer(Value) orelse is_float(Value)) andalso Value >= -1.0e15 andalso Value =< 1.0e15,
        Path, invalid_number);
check({integer, Min, Max}, Value, Path) ->
    require(is_integer(Value) andalso Value >= Min andalso Value =< Max, Path, invalid_integer);
check({enum, Values}, Value, Path) -> require(lists:member(Value, Values), Path, invalid_enum);
check({list, Kind, Min, Max}, Values, Path) when is_list(Values) ->
    require(length(Values) >= Min andalso length(Values) =< Max, Path, invalid_length),
    lists:foldl(fun(Value, Index) -> check(Kind, Value, Path ++ [Index]), Index + 1 end, 0, Values),
    ok;
check(definition, Value, Path) -> check(schema(definition), Value, Path);
check(labels, Value, Path) -> require(labels(Value), Path, invalid_labels);
check(step, Value = #{kind := child}, Path) ->
    check(step_descriptor(child), Value, Path),
    topology(maps:get(definition, Value));
check(step, Value = #{kind := map}, Path) ->
    check(step_descriptor(map), Value, Path),
    require(is_map(maps:get(input, Value, #{})), Path ++ [input], map_input_object_required),
    topology(maps:get(definition, Value));
check(step, Value = #{kind := service}, Path) ->
    check(step_descriptor(service), Value, Path),
    require(is_map(maps:get(input, Value, #{})), Path ++ [input], service_input_object_required),
    From = maps:get(input_from, Value, #{}),
    require(is_map(From) andalso map_size(From) =< 32 andalso lists:all(fun(P) ->
        is_list(P) andalso length(P) >= 1 andalso length(P) =< 16 andalso lists:all(fun is_binary/1, P)
    end, maps:values(From)), Path ++ [input_from], invalid_input_from);
check(step, Value = #{kind := Kind}, Path) when Kind =:= wait; Kind =:= sleep ->
    check(step_descriptor(Kind), Value, Path);
check(step, Value = #{kind := loop}, Path) ->
    check(step_descriptor(loop), Value, Path),
    require(byte_size(maps:get(id, Value)) > 0, Path ++ [id], empty_id);
check(step, Value = #{kind := Kind}, Path) when Kind =:= operation; Kind =:= gate ->
    check(step_descriptor(Kind), Value, Path);
check(json, Value, Path) when is_map(Value) ->
    lists:foreach(fun({Key, Item}) ->
        require(is_binary(Key), Path, binary_keys_required),
        check({text, 256}, Key, Path), check(json, Item, Path ++ [Key])
    end, maps:to_list(Value));
check(json, Value, Path) when is_list(Value) ->
    lists:foldl(fun(Item, Index) -> check(json, Item, Path ++ [Index]), Index + 1 end, 0, Value), ok;
check(json, Value, Path) when is_binary(Value) -> check({text, ?MAX_BYTES}, Value, Path);
check(json, Value, Path) when is_integer(Value) -> check({integer, -?MAX_INTEGER, ?MAX_INTEGER}, Value, Path);
check(json, Value, _) when is_float(Value); Value =:= true; Value =:= false; Value =:= null -> ok;
check(_, _, Path) -> invalid(Path, invalid_type).

topology(Definition) ->
    case maps:find(input_schema, Definition) of
        {ok, Schema} ->
            case loom_input_schema:valid(Schema) of
                ok -> ok;
                {error, SchemaPath, SchemaReason} -> invalid([input_schema | SchemaPath], SchemaReason)
            end;
        error -> ok
    end,
    case maps:find(message_schema, Definition) of
        {ok, MessageSchema} ->
            case loom_input_schema:valid(MessageSchema) of
                ok -> ok;
                {error, MessagePath, MessageReason} -> invalid([message_schema | MessagePath], MessageReason)
            end;
        error -> ok
    end,
    lists:foreach(fun({N, Step}) ->
            lists:foreach(fun(Field) ->
                case maps:find(Field, Step) of
                    {ok, StepSchema} ->
                        case loom_input_schema:valid(StepSchema) of
                            ok -> ok;
                            {error, OutPath, OutReason} -> invalid([steps, N - 1, Field | OutPath], OutReason)
                        end;
                    error -> ok
                end
            end, [output_schema, signal_schema])
    end, lists:enumerate(maps:get(steps, Definition, []))),
    flow_policy(maps:get(flow, Definition, none)),
    lists:foreach(fun({N, C}) -> conditions_valid(maps:get(filter, C, []), [cancel_on, N - 1, filter]) end,
        lists:enumerate(maps:get(cancel_on, Definition, []))),
    case maps:find(on_failure, Definition) of
        {ok, Handler} ->
            require(not maps:is_key(on_failure, Handler), [on_failure], nested_failure_handler),
            topology(Handler);
        error -> ok
    end,
    {Total, Children, Depth} = loom_children:size(Definition),
    require(Total =< 1024 andalso Children =< 64 andalso Depth =< 8, [steps], child_graph_limit_exceeded),
    {Expanded, _} = loom_loop:expand(Definition),
    %% Lowering may duplicate operation inputs. Bound the retained graph before
    %% storage; leave the established plain-DAG public payload budget intact.
    case lists:any(fun(S) -> lists:member(maps:get(kind, S), [loop, child, map]) end,
            maps:get(steps, Definition)) of
        true ->
            _ = bounded(Expanded, 0, {4096, 262144}),
            require(iolist_size(json:encode(Expanded, fun canonical/2)) =< 262144,
                [steps], expanded_payload_limit_exceeded);
        false -> ok
    end,
    topology_expanded(Expanded).
topology_expanded(#{steps := Steps, limits := #{max_steps := Max, max_attempts := MaxAttempts}}) ->
    require(length(Steps) =< Max, [steps], step_limit_exceeded),
    require(length(Steps) =< 256, [steps], step_limit_exceeded),
    lists:foreach(fun(#{id := Id, dependencies := Deps}) ->
        require(length(Deps) =:= length(lists:usort(Deps)), [steps, Id, dependencies], duplicate_dependency)
    end, Steps),
    case loom_graph:validate_dependencies(Steps) of
        {ok, _} -> repair_topology(Steps), retry_policies(Steps, MaxAttempts), conditions(Steps), spawns(Steps),
            placements(Steps), maps_over(Steps);
        {error, {invalid_graph, Reasons}} -> invalid([steps], {invalid_graph, Reasons})
    end.

%% A flow names at least one limit. Strategies other than queue act on
%% max_running; debounce supersedes queued runs itself, so it only queues.
flow_policy(none) -> ok;
flow_policy(Flow) ->
    require(lists:any(fun(K) -> maps:is_key(K, Flow) end, [max_running, rate, debounce]), [flow], flow_limit_required),
    Strategy = maps:get(strategy, Flow, queue),
    require(Strategy =:= queue orelse maps:is_key(max_running, Flow), [flow, strategy], strategy_requires_max_running),
    require(Strategy =:= queue orelse not maps:is_key(debounce, Flow), [flow, strategy], debounce_requires_queue),
    case Flow of
        #{debounce := #{wait_ms := Wait, max_wait_ms := MaxWait}} ->
            require(MaxWait >= Wait, [flow, debounce, max_wait_ms], max_wait_below_wait);
        _ -> ok
    end.

%% A map reads its list from a direct dependency, settled when the step starts.
maps_over(Steps) ->
    lists:foreach(fun
        (#{id := Id, kind := map, over := #{step := From}, dependencies := Deps}) ->
            require(lists:member(From, Deps), [steps, Id, over, step], map_dependency_required);
        (_) -> ok
    end, Steps).

%% Placement labels are at most 16 non-empty string pairs per set.
placements(Steps) ->
    lists:foreach(fun
        (#{id := Id, placement := P}) ->
            require(map_size(P) > 0, [steps, Id, placement], placement_required),
            [require(labels(maps:get(K, P)), [steps, Id, placement, K], invalid_labels) || K <- [require, prefer], maps:is_key(K, P)];
        (_) -> ok
    end, Steps).

labels(L) when is_map(L), map_size(L) =< 16 ->
    lists:all(fun({K, V}) -> label(K) andalso label(V) end, maps:to_list(L));
labels(_) -> false.
label(B) -> is_binary(B) andalso byte_size(B) > 0 andalso byte_size(B) =< 128.

%% Spawnable child definitions are checked like declared child steps.
spawns(Steps) ->
    lists:foreach(fun
        (#{id := Id, spawn := #{definitions := Defs}}) ->
            Names = [maps:get(name, D) || D <- Defs],
            require(length(Names) =:= length(lists:usort(Names)), [steps, Id, spawn, definitions], duplicate_spawn_name),
            lists:foreach(fun(#{definition := D}) -> topology(D) end, Defs);
        (_) -> ok
    end, Steps).

%% A condition reads only a direct dependency, so its value is settled when
%% the step becomes eligible. Exactly one comparison is declared.
conditions(Steps) ->
    lists:foreach(fun
        (#{id := Id, run_if := C, dependencies := Deps}) ->
            require(lists:member(maps:get(step, C), Deps), [steps, Id, run_if, step], condition_dependency_required),
            case loom_condition:valid(C) of
                ok -> ok;
                {error, Reason} -> invalid([steps, Id, run_if], Reason)
            end;
        (_) -> ok
    end, Steps).

%% Automatic retries are admissions like any other attempt, so the step policy
%% cannot exceed the definition's per-step ceiling. Repair owns its own loop.
retry_policies(Steps, MaxAttempts) ->
    lists:foreach(fun(#{id := Id, retry := R} = S) ->
        require(maps:get(max_attempts, R) =< MaxAttempts, [steps, Id, retry, max_attempts], retry_exceeds_max_attempts),
        require(not maps:is_key(repair, S), [steps, Id, retry], retry_conflicts_with_repair),
        require(loom_retry:delay_bounds_valid(R), [steps, Id, retry, max_delay_ms], invalid_retry_delay);
        (_) -> ok
    end, Steps).

%% Repair groups form a serial chain so progress has a single ordered meaning.
repair_topology(Steps) ->
    Repairs = [S || S <- Steps, maps:is_key(repair, S)],
    Ancestors = ancestors(Steps, #{}),
    lists:foreach(fun(#{id := Id, repair := R, dependencies := Deps}) ->
        Source = maps:get(evidence_step, R),
        require(lists:member(Source, Deps), [steps, Id, repair], evidence_dependency_required),
        require(lists:any(fun(S) -> maps:get(id, S) =:= Source andalso maps:get(kind, S) =:= operation end, Steps),
            [steps, Id, repair], operation_evidence_required),
        lists:foreach(fun(#{id := Other, repair := Peer}) ->
            case Other =/= Id andalso maps:get(group_id, Peer) =:= maps:get(group_id, R) of
                true ->
                    require(maps:without([evidence_step], R) =:= maps:without([evidence_step], Peer),
                        [steps, Id, repair], inconsistent_repair_policy),
                    require(lists:member(Other, maps:get(Id, Ancestors)) orelse lists:member(Id, maps:get(Other, Ancestors)),
                        [steps, Id, repair], unordered_repair_group);
                false -> ok
            end
        end, Repairs)
    end, Repairs).
ancestors([], Acc) -> Acc;
ancestors(Steps, Acc) ->
    {Ready, Rest} = lists:partition(fun(S) -> lists:all(fun(D) -> maps:is_key(D, Acc) end, maps:get(dependencies, S)) end, Steps),
    Next = lists:foldl(fun(S, A) ->
        Deps = maps:get(dependencies, S),
        A#{maps:get(id, S) => lists:usort(Deps ++ lists:append([maps:get(D, A) || D <- Deps]))}
    end, Acc, Ready),
    ancestors(Rest, Next).

%% A traversal budget also handles improper lists and deeply nested terms before
%% any schema processing. It never serializes an arbitrary tuple, pid or fun.
bounded(_, Depth, {Nodes, Bytes}) when Depth > ?MAX_DEPTH; Nodes =< 0; Bytes < 0 ->
    invalid([], payload_limit_exceeded);
bounded(Value, _, {Nodes, Bytes}) when is_binary(Value) ->
    Remaining = Bytes - byte_size(Value),
    require(Remaining >= 0, [], payload_limit_exceeded), {Nodes - 1, Remaining};
bounded(Value, Depth, {Nodes, Bytes}) when is_map(Value) ->
    require(map_size(Value) < Nodes, [], payload_limit_exceeded),
    maps:fold(fun(Key, Item, Budget) ->
        Next = bounded(Key, Depth + 1, Budget), bounded(Item, Depth + 1, Next)
    end, {Nodes - 1, Bytes}, Value);
bounded(Value, Depth, {Nodes, Bytes}) when is_list(Value) ->
    bounded_list(Value, Depth + 1, {Nodes - 1, Bytes});
bounded(Value, _, {Nodes, Bytes}) when is_atom(Value) ->
    {Nodes - 1, Bytes - byte_size(atom_to_binary(Value))};
bounded(Value, _, {Nodes, Bytes}) when is_integer(Value); is_float(Value) -> {Nodes - 1, Bytes - 8};
bounded(_, _, _) -> invalid([], unsupported_value).

bounded_list([], _, Budget) -> Budget;
bounded_list([Head | Tail], Depth, Budget) -> bounded_list(Tail, Depth, bounded(Head, Depth, Budget));
bounded_list(_, _, _) -> invalid([], improper_list).

require(true, _, _) -> ok;
require(false, Path, Reason) -> invalid(Path, Reason).
invalid(Path, Reason) -> throw({invalid, Path, Reason}).
error_map(Path, Reason) -> {error, #{schema_version => 1, code => invalid_input, path => Path, reason => Reason}}.
