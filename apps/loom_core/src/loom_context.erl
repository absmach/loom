%% Serialized domain boundary for execution-scoped MCP communication.
%% Capabilities exist only in this process; records use the configured store.
-module(loom_context).
-behaviour(gen_server).
-include_lib("loom_store/include/loom_store.hrl").
-export([start_link/0, issue/3, issue_planning/3, finish_planning/1,
         revoke/1, call/3, requests/1, resolve/3, pending/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
issue(ExecutionId, Owner, TtlMs) -> gen_server:call(?MODULE, {issue, ExecutionId, Owner, TtlMs}).
issue_planning(Snapshot, Owner, Limits) -> gen_server:call(?MODULE, {issue_planning, Snapshot, Owner, Limits}).
finish_planning(Token) -> gen_server:call(?MODULE, {finish_planning, Token}).
revoke(Token) -> gen_server:call(?MODULE, {revoke, Token}).
call(Token, Name, Args) -> gen_server:call(?MODULE, {tool, Token, Name, Args}, 10000).
resolve(Id, Answer, Actor) -> gen_server:call(?MODULE, {resolve, Id, Answer, Actor}).
requests(ProjectId) -> [item_map(I) || I <- items(ProjectId), I#context_item.kind =/= finding].
pending(TaskId) ->
    [I#context_item.id || I <- loom_store:list(context_items),
        I#context_item.task_id =:= TaskId, I#context_item.blocking, I#context_item.status =:= pending].

init([]) -> {ok, #{}}.
handle_call({issue_planning, Snapshot, Owner, Limits0}, _From, State) when is_pid(Owner), is_map(Limits0) ->
    Limits = maps:merge(#{timeout_ms => 300000, max_calls => 32, max_output_bytes => 131072}, Limits0),
    case valid_planning_limits(Limits) andalso is_map(Snapshot) andalso maps:is_key(files, Snapshot) of
        false -> {reply, {error, invalid_planning_limits}, State};
        true ->
            Token = binary:encode_hex(crypto:strong_rand_bytes(32)),
            Scope = #{kind => planning, snapshot => Snapshot, owner => Owner, limits => Limits,
                      expires => now_ms() + maps:get(timeout_ms, Limits),
                      monitor => erlang:monitor(process, Owner), calls => 0, output_bytes => 0, trace => []},
            {reply, {ok, Token}, maps:put(hash(Token), Scope, State)}
    end;
handle_call({finish_planning, Token}, {Owner, _}, State) ->
    case maps:find(hash(Token), State) of
        {ok, S = #{kind := planning, owner := Owner, snapshot := Snapshot}} ->
            Evidence = #{mode => mcp, baseline_revision => maps:get(baseline_revision, Snapshot),
                         calls => maps:get(calls, S), output_bytes => maps:get(output_bytes, S),
                         tool_calls => lists:reverse(maps:get(trace, S)), limits => maps:get(limits, S)},
            Reply = case maps:get(expires, S) > now_ms() of
                true -> {ok, Evidence};
                false -> {error, planning_timeout}
            end,
            {reply, Reply, remove(hash(Token), State)};
        _ -> {reply, {error, unauthorized}, State}
    end;
handle_call({issue, Id, Owner, Ttl}, _From, State) when is_pid(Owner), is_integer(Ttl), Ttl > 0, Ttl =< 3600000 ->
    case active_execution(Id, [queued, running]) of
        {ok, E, _} ->
            Token = binary:encode_hex(crypto:strong_rand_bytes(32)),
            Scope = #{execution => E#execution.id, expires => now_ms() + Ttl,
                      monitor => erlang:monitor(process, Owner)},
            {reply, {ok, Token}, maps:put(hash(Token), Scope, State)};
        Error -> {reply, Error, State}
    end;
handle_call({revoke, Token}, _From, State) ->
    {reply, ok, remove(hash(Token), State)};
handle_call({tool, Token, Name, Args}, _From, State) ->
    case maps:find(hash(Token), State) of
        {ok, S = #{kind := planning}} ->
            {Reply, Updated} = planning_call(Name, Args, S),
            {reply, Reply, maps:put(hash(Token), Updated, State)};
        _ ->
            Reply = case authorized(Token, State) of
                {ok, E, T} -> dispatch(Name, Args, E, T);
                Error -> Error
            end,
            {reply, Reply, State}
    end;
handle_call({resolve, Id, Answer, Actor}, _From, State) ->
    {reply, resolve_request(Id, Answer, Actor), State};
handle_call(_, _From, State) -> {reply, {error, invalid_request}, State}.
handle_cast(_, State) -> {noreply, State}.
handle_info({'DOWN', Ref, process, _, _}, State) ->
    {noreply, maps:filter(fun(_, S) -> maps:get(monitor, S) =/= Ref end, State)};
handle_info(_, State) -> {noreply, State}.

now_ms() -> erlang:monotonic_time(millisecond).
hash(Token) when is_binary(Token) -> crypto:hash(sha256, Token);
hash(_) -> invalid.
valid_planning_limits(#{timeout_ms := Ttl, max_calls := Calls, max_output_bytes := Bytes} = Limits) ->
    map_size(Limits) =:= 3 andalso is_integer(Ttl) andalso Ttl > 0 andalso Ttl =< 3600000 andalso
    is_integer(Calls) andalso Calls > 0 andalso Calls =< 128 andalso
    is_integer(Bytes) andalso Bytes >= 1024 andalso Bytes =< 1048576.

planning_call(Name, Args, Scope = #{expires := Expiry}) ->
    case Expiry > now_ms() of
        false -> {{error, expired_scope}, Scope};
        true -> planning_dispatch(Name, Args, Scope)
    end.
planning_dispatch(<<"tools/list">>, Args, Scope) when Args =:= #{} ->
    {{ok, #{tools => loom_repository_context:tools()}}, Scope};
planning_dispatch(Name, Args, Scope = #{snapshot := Snapshot, calls := Calls, output_bytes := Bytes,
                                      limits := #{max_calls := MaxCalls, max_output_bytes := MaxBytes}}) ->
    case Calls < MaxCalls andalso Bytes < MaxBytes of
        false -> {{error, planning_budget_exhausted}, Scope};
        true ->
            Result0 = loom_repository_context:call(Snapshot, Name, Args),
            Size = case Result0 of {ok, Data} -> iolist_size(json:encode(Data)); _ -> 0 end,
            {Result, Used} = case {maps:get(expires, Scope) > now_ms(), Bytes + Size =< MaxBytes} of
                {false, _} -> {{error, expired_scope}, 0};
                {true, true} -> {Result0, Size};
                {true, false} -> {{error, planning_budget_exhausted}, 0}
            end,
            %% Store only validated argument shapes; never copy arbitrary denied input into history.
            Entry0 = #{tool => case byte_size_safe(Name) =< 128 of true -> Name; false -> <<"unknown">> end,
                       output_bytes => Used},
            Entry = case Result of
                {ok, _} -> Entry0#{arguments => Args, status => ok};
                {error, Reason} -> Entry0#{status => error, reason => Reason}
            end,
            {Result, Scope#{calls => Calls + 1, output_bytes => Bytes + Used,
                            trace => [Entry|maps:get(trace, Scope)]}}
    end.
byte_size_safe(B) when is_binary(B) -> byte_size(B);
byte_size_safe(_) -> 129.
remove(Key, State) ->
    case maps:take(Key, State) of
        {#{monitor := Ref}, Rest} -> erlang:demonitor(Ref, [flush]), Rest;
        error -> State
    end.
authorized(Token, State) ->
    case maps:find(hash(Token), State) of
        {ok, #{execution := Id, expires := Until}} ->
            case Until > now_ms() of
                true -> active_execution(Id, [running]);
                false -> {error, expired_scope}
            end;
        error -> {error, unauthorized}
    end.
active_execution(Id, Allowed) ->
    case loom_store:get(executions, Id) of
        {ok, E} ->
            case {lists:member(E#execution.status, Allowed), loom_store:get(tasks, E#execution.task_id),
                  loom_store:get(projects, E#execution.project_id)} of
                {true, {ok, T = #task{status = running}}, {ok, #project{status = active}}}
                  when T#task.project_id =:= E#execution.project_id -> {ok, E, T};
                _ -> {error, stale_execution}
            end;
        _ -> {error, stale_execution}
    end.

dispatch(<<"tools/list">>, Args, _, _) when Args =:= #{} -> {ok, #{tools => tools()}};
dispatch(Name, Args, E, T) when is_map(Args) ->
    case [Spec || Spec = #{name := N} <- tools(), N =:= Name] of
        [#{inputSchema := Schema}] ->
            case valid(Args, Schema) of
                true -> operation(Name, Args, E, T);
                false -> {error, invalid_arguments}
            end;
        [] -> {error, unknown_tool}
    end;
dispatch(_, _, _, _) -> {error, invalid_arguments}.

tools() ->
    Key = text(128), Revision = (text(64))#{pattern => <<"^([0-9a-fA-F]{40}|[0-9a-fA-F]{64})$">>},
    [spec(<<"loom_read_context">>, <<"Read assigned task, predecessor summaries, shared findings and question resolutions. Use next_cursor as after_id to page.">>,
          #{<<"after_id">> => #{type => <<"integer">>, minimum => 0},
            <<"limit">> => #{type => <<"integer">>, minimum => 1, maximum => 20}}, []),
     spec(<<"loom_publish_finding">>, <<"Record a discovery with its source Git revision. Reuse the same idempotency key only for an identical retry.">>,
          #{<<"summary">> => text(512), <<"details">> => text(4096), <<"source_revision">> => Revision,
            <<"idempotency_key">> => Key}, [<<"summary">>, <<"source_revision">>, <<"idempotency_key">>]),
     spec(<<"loom_ask_question">>, <<"Ask the operator a clarification question. A blocking question prevents task completion until answered; pending is not approval.">>,
          #{<<"question">> => text(2048), <<"blocking">> => #{type => <<"boolean">>}, <<"idempotency_key">> => Key},
          [<<"question">>, <<"blocking">>, <<"idempotency_key">>]),
     spec(<<"loom_report_blocker">>, <<"Record why work cannot proceed. Stop dependent work and finish your turn; Loom holds the task until the operator resolves the blocker.">>,
          #{<<"summary">> => text(512), <<"evidence">> => text(4096), <<"source_revision">> => Revision,
            <<"idempotency_key">> => Key}, [<<"summary">>, <<"source_revision">>, <<"idempotency_key">>])].
text(Max) -> #{type => <<"string">>, minLength => 1, maxLength => Max}.
spec(Name, Description, Properties, Required) ->
    #{name => Name, description => Description,
      inputSchema => #{type => <<"object">>, properties => Properties,
                       required => Required, additionalProperties => false}}.
valid(Args, #{properties := Props, required := Required}) ->
    lists:all(fun(K) -> maps:is_key(K, Args) end, Required) andalso
    lists:all(fun({K,V}) -> case maps:find(K, Props) of
        {ok, S} -> valid_value(V, S); error -> false end end, maps:to_list(Args)).
valid_value(V, #{type := <<"string">>, maxLength := Max} = S) when is_binary(V) ->
    byte_size(V) > 0 andalso byte_size(V) =< Max andalso
    case maps:find(pattern, S) of
        {ok, Pattern} -> re:run(V, Pattern, [{capture, none}]) =:= match;
        error -> true
    end;
valid_value(V, #{type := <<"integer">>, minimum := Min} = S) when is_integer(V) ->
    V >= Min andalso V =< maps:get(maximum, S, 9007199254740991);
valid_value(V, #{type := <<"boolean">>}) -> is_boolean(V);
valid_value(_, _) -> false.

operation(<<"loom_read_context">>, Args, E, T) ->
    After = maps:get(<<"after_id">>, Args, 0), Limit = maps:get(<<"limit">>, Args, 10),
    Available = [I || I <- items(T#task.project_id), I#context_item.event_id > After],
    Page = lists:sublist(Available, Limit), More = length(Available) > Limit,
    Next = case {More, Page} of {true, [_|_]} -> (lists:last(Page))#context_item.event_id; _ -> null end,
    Predecessors = [#{id => P#task.id, status => P#task.status, baseline_revision => nullable(P#task.base_commit)}
        || Id <- lists:sublist(T#task.dependencies, 20), {ok, P} <- [loom_store:get(tasks, Id)],
           P#task.project_id =:= T#task.project_id],
    ok = loom_store:append_event(#event{id = loom_store:next_event_id(), project_id = T#task.project_id,
        task_id = T#task.id, type = context_read, at = erlang:system_time(second),
        payload = #{execution_id => E#execution.id, item_ids => [I#context_item.id || I <- Page],
                    baseline_revision => nullable(T#task.base_commit)}}),
    {ok, #{task_id => T#task.id, project_id => T#task.project_id,
           baseline_revision => nullable(T#task.base_commit), branch => nullable(T#task.branch),
           title => bounded(T#task.title, 1024), description => bounded(T#task.description, 8192),
           predecessors => Predecessors, predecessors_truncated => length(T#task.dependencies) > 20,
           items => [item_map(I) || I <- Page], next_cursor => Next, truncated => More}};
operation(Name, Args, E, T) ->
    Kind = case Name of <<"loom_publish_finding">> -> finding; <<"loom_ask_question">> -> question;
                       <<"loom_report_blocker">> -> blocker end,
    Key = maps:get(<<"idempotency_key">>, Args), Existing = items(T#task.project_id),
    Matches = [I || I <- Existing, I#context_item.execution_id =:= E#execution.id,
                                  I#context_item.idempotency_key =:= Key],
    case Matches of
        [#context_item{kind = Kind, data = Args} = I] -> {ok, item_map(I)};
        [_|_] -> {error, idempotency_conflict};
        [] when length(Existing) >= 1000 -> {error, context_limit_reached};
        [] ->
            Blocking = Kind =:= blocker orelse maps:get(<<"blocking">>, Args, false),
            Status = case Kind of finding -> recorded; _ -> pending end,
            I = #context_item{id = loom_store:next_id(<<"context">>), project_id = T#task.project_id,
                task_id = T#task.id, execution_id = E#execution.id, kind = Kind, data = Args,
                blocking = Blocking, status = Status, idempotency_key = Key,
                at = erlang:system_time(second), event_id = loom_store:next_event_id()},
            ok = loom_store:put(context_items, I), event(I, context_recorded),
            case Kind of finding -> ok; _ -> loom_notification_service:publish(context_requested, T#task.project_id, T#task.id) end,
            {ok, item_map(I)}
    end.

resolve_request(Id, Answer, Actor) ->
    case valid_value(Answer, text(4096)) andalso valid_value(Actor, text(256)) of
        false -> {error, invalid_arguments};
        true -> case loom_store:get(context_items, Id) of
            {ok, I = #context_item{status = pending}} ->
                Resolved = I#context_item{status = resolved, answer = Answer, resolved_by = Actor,
                                         event_id = loom_store:next_event_id()},
                ok = loom_store:put(context_items, Resolved), event(Resolved, context_resolved),
                {ok, item_map(Resolved)};
            {ok, #context_item{status = resolved, answer = Answer, resolved_by = Actor} = I} -> {ok, item_map(I)};
            {ok, _} -> {error, request_not_pending};
            _ -> {error, request_not_found}
        end
    end.
items(ProjectId) ->
    lists:sort(fun(A,B) -> A#context_item.event_id < B#context_item.event_id end,
        loom_store:list_by(context_items, fun(I) -> I#context_item.project_id =:= ProjectId end)).
item_map(I) ->
    #{id => I#context_item.id, project_id => I#context_item.project_id, task_id => I#context_item.task_id,
      execution_id => I#context_item.execution_id, kind => I#context_item.kind, data => I#context_item.data,
      status => I#context_item.status, blocking => I#context_item.blocking, answer => nullable(I#context_item.answer),
      resolved_by => nullable(I#context_item.resolved_by), at => I#context_item.at, event_id => I#context_item.event_id}.
event(I, Type) -> loom_store:append_event(#event{id = I#context_item.event_id,
    project_id = I#context_item.project_id, task_id = I#context_item.task_id, type = Type,
    payload = item_map(I), at = erlang:system_time(second)}).
nullable(undefined) -> null;
nullable(V) when is_list(V) -> unicode:characters_to_binary(V);
nullable(V) -> V.
bounded(undefined, _) -> <<>>;
bounded(V, N) ->
    B = unicode:characters_to_binary(V),
    unicode:characters_to_binary(lists:sublist(unicode:characters_to_list(B), N)).
