%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Workflow versions and operations deployed to a running instance (ADR 0014).
%%
%% A deployment is data: definitions, and how their operations run. An operation is
%% one that remote workers run or a declared HTTP destination, never other code.
%%
%% - A version never changes. Other content under its name and version is refused,
%%   also after it was retired.
%% - Each version is held by the sources that deployed it (a folder, the API). A
%%   source may deploy its full set (`replace`), which lets go of the rest of its
%%   versions. A version nobody holds is retired: it starts no new runs.
%% - Operations stay when a version is retired, so its runs can finish, and a failed
%%   one can be retried. What a run pins of them (loom_continuation:binding/1) never
%%   changes; the rest, such as a lease, address or contract, a later deployment may change.
%%
%% One deployment is one transaction. The instance reads what is deployed from its
%% own table, which is written after the commit and loaded again at start, so a crash
%% in between loses nothing. Commands run in loom_instance_recovery, one at a time.
-module(loom_deployment).
-include_lib("loom_store/include/loom_store.hrl").
-export([deploy/3, retire/3, list/2, get/4, workflow/3, workflows/1, operations/1]).
-export([command/4, load/1, refresh/1]).

-define(STATE, deployments).
-define(MAX_WORKFLOWS, 1000).
-define(MAX_OPERATIONS, 1000).
-define(KEPT_RETIRED, 1000).
%% Built-in operations that only call what their settings allow.
-define(BUILT_IN, ['Elixir.Loom.HTTP']).

%% Command: source, workflows ([Definition]), operations (#{Key => Entry}, what to set)
%% and optionally default (the entry of an operation that is named but not known),
%% replace, dry_run, and overwrite, which lets a development server change versions.
deploy(Instance, Context, Command) -> request(deploy, Instance, Context, Command).
%% Command: source, workflows ([{Name, Version}]), operations ([{Name, Version}]).
retire(Instance, Context, Command) -> request(retire, Instance, Context, Command).

request(Type, Instance, Context, Command) ->
    case {loom_protocol:validate(context, Context), valid(Type, Command)} of
        {{ok, _}, true} ->
            loom_api:command(fun() ->
                Options = loom_instance:options(Instance),
                case loom_authorization:check(Options, manage_deployments, Context, (resource(Options, Context))#{
                        command => Type, source => maps:get(source, Command), workflows => names(Type, Command)}) of
                    ok -> gen_server:call(loom_instance:service(Instance, loom_instance_recovery),
                        {deployment, Type, Context, Command}, 60000);
                    Error -> Error
                end
            end);
        {{ok, _}, false} -> loom_workflow:error_result(invalid_request);
        {{ok, _}, Error} -> Error;
        {Error, _} -> Error
    end.

%% The active versions and those retired last, without their definitions, and every
%% deployed operation.
list(Instance, Context) ->
    observe(Instance, Context, fun(Options) ->
        #{revision := Revision, workflows := Active, retired := Retired} = state(Options),
        {ok, #{schema_version => 1, instance_id => maps:get(instance_id, Options), revision => Revision,
            workflows => [view(K, M) || {K, M} <- lists:sort(maps:to_list(Active))],
            retired => [view(K, M) || {K, M} <- Retired],
            operations => [operation(K, E) || {K, E} <- lists:sort(maps:to_list(loom_operations:deployed(Options)))]}}
    end).

%% One version with its definition, also when it was retired.
get(Instance, Context, Name, Version) ->
    observe(Instance, Context, fun(Options) ->
        case loom_store:get(loom_services:store(Options), capacity_controls, {deployment, Name, Version}) of
            {ok, #capacity_control{data = #{version := 1, definition := D} = Row}} ->
                {ok, (view({Name, Version}, Row))#{schema_version => 1, definition => D}};
            _ -> loom_workflow:error_result(not_found)
        end
    end).

observe(Instance, Context, Fun) ->
    case loom_protocol:validate(context, Context) of
        {ok, _} -> loom_api:call(fun() ->
            Options = loom_instance:options(Instance),
            case loom_authorization:check(Options, observe_deployments, Context, resource(Options, Context)) of
                ok -> Fun(Options);
                Error -> Error
            end end);
        Error -> Error
    end.

%% For the host's own lookups: the definition of an active version, and the keys and
%% digests of all active ones.
workflow(Instance, Name, Version) ->
    #{deployed_operations := Table} = loom_instance:options(Instance),
    case ets:lookup(Table, {workflow, Name, Version}) of [{_, D}] -> {ok, D}; [] -> error end.
workflows(Instance) ->
    #{workflows := Active} = state(loom_instance:options(Instance)),
    maps:map(fun(_, #{digest := Digest}) -> Digest end, Active).

%% Every operation a definition names: of its steps and their undo, of loop phases,
%% failure handlers, and the definitions of child, map and spawn steps.
operations(#{steps := Steps} = Definition) ->
    lists:usort(lists:append([step(S) || S <- Steps]) ++
        case Definition of #{on_failure := #{steps := _} = H} -> operations(H); _ -> [] end).
step(S) ->
    Own = case S of
        #{kind := operation} -> [S, maps:get(compensate, S, none)];
        #{kind := loop, generate := G, verify := V} -> [G, V];
        _ -> []
    end,
    Nested = [D || #{definition := D} <- [S | maps:get(definitions, maps:get(spawn, S, #{}), [])]],
    [{N, V} || #{operation := N, operation_version := V} <- Own] ++ lists:append([operations(D) || D <- Nested]).

%% --- Commands, one at a time in loom_instance_recovery ---

command(Type, Options, Context, Command) ->
    ok = refresh(Options),
    case ets:member(table(Options), stale) of
        true -> loom_workflow:error_result(unavailable);
        false -> change(Type, Options, Context, Command)
    end.

change(Type, Options, Context, Command) ->
    Reply = loom_api:command(fun() ->
        Store = loom_services:store(Options),
        loom_store:transaction(Store, fun() ->
            State = stored(Store),
            case plan(Type, Store, State, Options, Context, Command) of
                {ok, State, Result, _, _} -> {ok, Result, none};
                {ok, _, Result, _, _} when map_get(dry_run, Result) -> {ok, Result, none};
                {ok, Next, Result, Rows, Gone} ->
                    [ok = loom_store:put(Store, capacity_controls, #capacity_control{id = Id, data = Data})
                        || {Id, Data} <- [{?STATE, Next} | Rows]],
                    [ok = loom_store:delete(Store, capacity_controls, {deployed_operation, N, V}) || {N, V} <- Gone],
                    {ok, Result, {Next, Rows}};
                Error -> Error
            end
        end)
    end),
    case Reply of
        {ok, Result, none} -> {ok, Result};
        {ok, Result, {Next, Rows}} -> publish(Options, Next, Rows), {ok, Result};
        %% It may have been committed: read what is true before the next command.
        {error, #{durability := unknown}} -> stale(Options), refresh(Options), Reply;
        _ -> Reply
    end.

plan(deploy, Store, State, Options, Context, Command) ->
    #{workflows := Active, operations := Known, revision := Revision} = State,
    #{source := Source, workflows := Definitions, operations := Set} = Command,
    Overwrite = maps:get(overwrite, Command, false), Now = loom_clock:now_ms(),
    Host = maps:get(operations, Options, #{}), Deployed = loom_operations:deployed(Options),
    Named = lists:usort(lists:append([operations(D) || D <- Definitions])),
    Default = case Command of #{default := E} -> #{K => E || K <- Named}; _ -> #{} end,
    New = normal(maps:merge(maps:without(Known, Default), Set)),
    Changed = #{K => E || K := E <- maps:without(maps:keys(Host), New), maps:get(K, Deployed, none) =/= E},
    Registry = maps:merge(maps:merge(Deployed, Changed), Host),
    Versions = [{{maps:get(name, D), maps:get(definition_version, D)}, D} || D <- Definitions],
    Digests = maps:from_list([{K, digest(D)} || {K, D} <- Versions]),
    Rows = maps:from_list([{K, Data} || {{N, V} = K, _} <- Versions,
        case Active of #{K := #{digest := G}} -> G =/= maps:get(K, Digests); _ -> true end,
        {ok, #capacity_control{data = Data}} <- [loom_store:get(Store, capacity_controls, {deployment, N, V})]]),
    %% What this source holds no longer, when it deploys its full set.
    Dropped = case maps:get(replace, Command, false) of
        true -> [K || {K, #{sources := S}} <- lists:sort(maps:to_list(Active)),
            lists:member(Source, S), not maps:is_key(K, Digests)];
        false -> []
    end,
    {Kept, Retired} = release(Source, Dropped, State, Now),
    Held = [{K, case maps:get(K, Kept, none) of
        #{digest := G, sources := S} = M when map_get(K, Digests) =:= G -> M#{sources => lists:usort([Source | S])};
        _ -> #{digest => maps:get(K, Digests), sources => [Source], deployed_by => actor(Context),
            deployed_at_unix_ms => Now, retired_at_unix_ms => null}
    end} || {K, _} <- Versions],
    NextActive = maps:merge(Kept, maps:from_list(Held)),
    NextKnown = lists:usort(Known ++ maps:keys(Changed)),
    Problems =
        [problem(workflow, K, duplicate_version) || K <- duplicates([K || {K, _} <- Versions])] ++
        [problem(workflow, K, version_changed) || not Overwrite, {K, #{digest := G}} <- lists:sort(maps:to_list(Rows)),
            G =/= maps:get(K, Digests)] ++
        [(problem(operation, K, operation_changed))#{fields => F} || not Overwrite,
            {K, E} <- lists:sort(maps:to_list(Changed)), #{K := Old} <- [Deployed], F <- [changed(Old, E)], F =/= []] ++
        [problem(operation, K, configured_by_host) || K <- lists:sort(maps:keys(maps:with(maps:keys(Host), Set)))] ++
        lists:append([invalid(K, D, Registry, Options) || {K, D} <- Versions]) ++
        [#{kind => deployment, problem => too_many_workflows, limit => ?MAX_WORKFLOWS} || map_size(NextActive) > ?MAX_WORKFLOWS] ++
        [#{kind => deployment, problem => too_many_operations, limit => ?MAX_OPERATIONS} || length(NextKnown) > ?MAX_OPERATIONS],
    case Problems of
        [] ->
            Fresh = [K || {K, M} <- Held, maps:get(K, Active, none) =/= M],
            Next = State#{workflows => NextActive, operations => NextKnown,
                retired => [R || {K, _} = R <- Retired, not maps:is_key(K, NextActive)]},
            Writes = [{{deployment, N, V}, M#{version => 1, definition => proplists:get_value(K, Versions)}}
                    || {{N, V} = K, M} <- Held, lists:member(K, Fresh)] ++
                released(Store, Dropped, Next) ++
                [{{deployed_operation, N, V}, #{version => 1, entry => E}} || {{N, V}, E} <- maps:to_list(Changed)],
            Deploys = [K || {K, #{digest := G}} <- Held,
                case Active of #{K := #{digest := G}} -> false; _ -> true end],
            Result = result(Options, Command, #{deployed => refs(Deploys, NextActive),
                unchanged => refs([K || {K, _} <- Held, not lists:member(K, Deploys)], NextActive),
                retired => refs([K || K <- Dropped, not maps:is_key(K, NextActive)], Active),
                operations => [operation(K, E) || {K, E} <- lists:sort(maps:to_list(Changed))]}),
            finish(State, Next, Writes, [], Revision, Result);
        _ -> refused(Problems)
    end;
plan(retire, Store, State, Options, _, Command) ->
    #{workflows := Active, operations := Known, revision := Revision, retired := Old} = State,
    #{source := Source, workflows := Keys0, operations := Operations0} = Command,
    Keys = lists:usort(Keys0), Operations = lists:usort(Operations0),
    Mine = [K || K <- Keys, maps:is_key(K, Active)],
    {Kept, Retired} = release(Source, Mine, State, loom_clock:now_ms()),
    Used = #{O => K || K := _ <- Kept, O <- case ets:lookup(table(Options), {workflow, element(1, K), element(2, K)}) of
        [{_, D}] -> operations(D); [] -> [] end},
    Problems =
        [problem(workflow, K, not_deployed) || {N, V} = K <- Keys, not maps:is_key(K, Active),
            not lists:keymember(K, 1, Old),
            loom_store:get(Store, capacity_controls, {deployment, N, V}) =:= {error, not_found}] ++
        [(problem(workflow, K, held_by_other_source))#{sources => maps:get(sources, maps:get(K, Kept))}
            || K <- Mine, maps:is_key(K, Kept)] ++
        [problem(operation, K, not_deployed) || K <- Operations, not lists:member(K, Known)] ++
        [(problem(operation, K, operation_in_use))#{workflow => element(1, W), workflow_version => element(2, W)}
            || K <- Operations, #{K := W} <- [Used]],
    case Problems of
        [] ->
            Next = State#{workflows => Kept, retired => Retired, operations => Known -- Operations},
            Result = result(Options, Command, #{retired => refs(Mine, Active),
                operations_removed => [#{operation => N, version => V} || {N, V} <- Operations]}),
            finish(State, Next, released(Store, Mine, Next), Operations, Revision, Result);
        _ -> refused(Problems)
    end.

finish(State, State, Writes, _, Revision, Result) when Writes =:= [] ->
    {ok, State, Result#{revision => Revision}, [], []};
finish(_, Next, Writes, Gone, Revision, Result) ->
    {ok, Next#{revision => Revision + 1}, Result#{revision => Revision + 1}, Writes, Gone}.

%% Source lets go of Keys: {the versions still held, the retired ones, newest first}.
release(Source, Keys, #{workflows := Active, retired := Retired}, Now) ->
    lists:foldl(fun(K, {Kept, Gone}) ->
        #{K := #{sources := Sources} = M} = Kept,
        case lists:delete(Source, Sources) of
            [] -> {maps:remove(K, Kept), lists:sublist(
                [{K, M#{sources => [], retired_at_unix_ms => Now}} | lists:keydelete(K, 1, Gone)], ?KEPT_RETIRED)};
            Others -> {Kept#{K := M#{sources => Others}}, Gone}
        end
    end, {Active, Retired}, Keys).

%% The rows of the versions a source let go of.
released(Store, Keys, #{workflows := Active, retired := Retired}) ->
    [begin
        M = case Active of #{K := Held} -> Held; _ -> proplists:get_value(K, Retired) end,
        {ok, #capacity_control{data = Row}} = loom_store:get(Store, capacity_controls, {deployment, N, V}),
        {{deployment, N, V}, maps:merge(Row, M)}
    end || {N, V} = K <- Keys].

invalid({_, _} = Key, Definition, Registry, Options) ->
    case loom_protocol:validate_definition(Definition, Registry) of
        {ok, _} ->
            case loom_saga:check_definition(Definition, Options#{operations => Registry}) of
                ok -> [];
                {error, E} -> [(problem(workflow, Key, invalid_definition))#{detail => detail(E)}]
            end;
        {error, E} -> [(problem(workflow, Key, invalid_definition))#{detail => detail(E)}]
    end.
detail(E) -> maps:with([code, path, reason, steps], E).

%% What a run pins of an operation, and whether its calls are recorded.
changed(Old, New) ->
    Pin = fun(E) -> (loom_continuation:binding(E))#{journaled => maps:get(journaled, E, false)} end,
    {A, B} = {Pin(Old), Pin(New)},
    [F || F <- lists:sort(maps:keys(maps:merge(A, B))), maps:get(F, A, undefined) =/= maps:get(F, B, undefined)].

%% --- The instance's table ---

%% At start, before anything recovers or runs.
load(Options) ->
    Store = loom_services:store(Options),
    _ = [code:ensure_loaded(M) || M <- ?BUILT_IN],
    State = #{workflows := Active, operations := Known} = stored(Store),
    publish(Options, State, [{Id, row(Store, Id)} || Id <-
        [{deployment, N, V} || {N, V} <- maps:keys(Active)] ++ [{deployed_operation, N, V} || {N, V} <- Known]]),
    ets:delete(table(Options), stale), ok.

%% After an uncertain commit. Until it succeeds, it is tried again every second.
refresh(Options) ->
    case ets:member(table(Options), stale) of
        true -> loom_api:background(fun() -> load(Options) end, skipped), ok;
        false -> ok
    end.
stale(Options) -> ets:insert(table(Options), {stale, true}).

publish(Options, #{workflows := Active, operations := Known} = State, Rows) ->
    Table = table(Options),
    %% One insert: no reader sees a version without its operations.
    true = ets:insert(Table, [{state, State} | [case Id of
        {deployment, N, V} -> {{workflow, N, V}, maps:get(definition, Data)};
        {deployed_operation, N, V} -> {{N, V}, maps:get(entry, Data)}
    end || {Id, Data} <- Rows]]),
    _ = [ets:delete(Table, Key) || {Key} <- ets:select(Table, [{{'$1', '_'}, [], [{{'$1'}}]}]), case Key of
        {workflow, N, V} -> not maps:is_key({N, V}, Active);
        {_, _} -> not lists:member(Key, Known);
        _ -> false
    end],
    ok.

state(Options) ->
    case ets:lookup(table(Options), state) of [{_, State}] -> State; [] -> empty() end.
table(#{deployed_operations := Table}) -> Table.

stored(Store) ->
    case loom_store:get(Store, capacity_controls, ?STATE) of
        {ok, #capacity_control{data = #{version := 1} = State}} -> State;
        {error, not_found} -> empty()
    end.
row(Store, Id) ->
    {ok, #capacity_control{data = #{version := 1} = Data}} = loom_store:get(Store, capacity_controls, Id), Data.
empty() -> #{version => 1, revision => 0, workflows => #{}, retired => [], operations => []}.

%% --- Shapes ---

valid(deploy, #{source := Source, workflows := Definitions, operations := Set} = C) ->
    only(C, [schema_version, source, workflows, operations, default, replace, dry_run, overwrite]) andalso
        version(C) andalso name(Source) andalso is_list(Definitions) andalso length(Definitions) =< ?MAX_WORKFLOWS andalso
        lists:all(fun(F) -> is_boolean(maps:get(F, C, false)) end, [replace, dry_run, overwrite]) andalso
        is_map(Set) andalso map_size(Set) =< ?MAX_OPERATIONS andalso lists:all(fun entry/1, maps:to_list(Set)) andalso
        (not maps:is_key(default, C) orelse entry({{<<"default">>, <<"1">>}, maps:get(default, C)})) andalso
        definitions(Definitions, 0);
valid(retire, #{source := Source, workflows := Keys, operations := Operations} = C) ->
    only(C, [schema_version, source, workflows, operations, dry_run]) andalso version(C) andalso name(Source) andalso
        is_boolean(maps:get(dry_run, C, false)) andalso keys(Keys) andalso keys(Operations);
valid(_, _) -> false.

definitions([], _) -> true;
definitions([D | Rest], I) ->
    case loom_protocol:validate(definition, D) of
        {ok, _} -> definitions(Rest, I + 1);
        {error, #{path := Path} = E} when is_list(Path) -> {error, E#{path => [workflows, I | Path]}};
        Error -> Error
    end.

%% Data only: what remote workers run, or a built-in destination.
entry({_, Entry} = E) when is_map(Entry) ->
    loom_instance:valid_operation(E) andalso
        (maps:get(dispatch, Entry, execute) =:= remote orelse lists:member(maps:get(module, Entry), ?BUILT_IN)) andalso
        element(1, loom_pg_codec:encode(Entry)) =:= ok;
entry(_) -> false.
normal(Entries) ->
    maps:map(fun(_, #{dispatch := remote} = E) -> E#{module => loom_deployed_remote, options => #{}}; (_, E) -> E end, Entries).

only(C, Allowed) -> maps:keys(maps:without(Allowed, C)) =:= [].
version(C) -> maps:get(schema_version, C, undefined) =:= 1.
name(V) -> is_binary(V) andalso byte_size(V) > 0 andalso byte_size(V) =< 256
    andalso unicode:characters_to_binary(V, utf8, utf8) =:= V.
keys(Keys) -> is_list(Keys) andalso length(Keys) =< ?MAX_WORKFLOWS
    andalso lists:all(fun({N, V}) -> name(N) andalso name(V); (_) -> false end, Keys).
names(deploy, #{workflows := Ds}) -> [{maps:get(name, D), maps:get(definition_version, D)} || D <- Ds];
names(retire, #{workflows := Keys}) -> Keys.
duplicates(Keys) -> lists:usort(Keys -- lists:usort(Keys)).

digest(Definition) -> {ok, Digest} = loom_protocol:digest(definition, Definition), Digest.
actor(Context) -> maps:get(id, maps:get(actor, Context)).
resource(Options, Context) -> #{instance_id => maps:get(instance_id, Options), scope => maps:get(scope, Context)}.
problem(workflow, {N, V}, Problem) -> #{kind => workflow, name => N, version => V, problem => Problem};
problem(operation, {N, V}, Problem) -> #{kind => operation, operation => N, version => V, problem => Problem}.
refused(Problems) -> {error, #{schema_version => 1, code => deployment_refused, problems => Problems}}.
refs(Keys, Metas) -> [#{name => N, version => V, definition_digest => maps:get(digest, maps:get(K, Metas))}
    || {N, V} = K <- lists:sort(Keys)].
result(Options, Command, R) -> R#{schema_version => 1, instance_id => maps:get(instance_id, Options),
    source => maps:get(source, Command), dry_run => maps:get(dry_run, Command, false)}.
view({N, V}, M) -> (maps:with([sources, deployed_by, deployed_at_unix_ms, retired_at_unix_ms], M))#{
    name => N, version => V, definition_digest => maps:get(digest, M)}.
operation({N, V}, E) -> (maps:with([effect, lease_ms, recovery, automatic_retry, contract], E))#{operation => N, version => V,
    journaled => maps:get(journaled, E, false),
    runs_on => case maps:get(dispatch, E, execute) of remote -> workers; _ -> server end}.
