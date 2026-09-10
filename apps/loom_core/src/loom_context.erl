%% Serialized domain boundary for execution-scoped MCP communication.
%% Capabilities exist only in this process; records use the configured store.
-module(loom_context).
-behaviour(gen_server).
-include_lib("loom_store/include/loom_store.hrl").
-export([start_link/0, issue/3, issue_planning/3, finish_planning/1,
         revoke/1, call/3, requests/1, resolve/3, pending/1,
         claim_question/4, finish_question/3, shared/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
issue(ExecutionId, Owner, TtlMs) -> gen_server:call(?MODULE, {issue, ExecutionId, Owner, TtlMs}).
issue_planning(Snapshot, Owner, Limits) -> gen_server:call(?MODULE, {issue_planning, Snapshot, Owner, Limits}).
finish_planning(Token) -> gen_server:call(?MODULE, {finish_planning, Token}).
revoke(Token) -> gen_server:call(?MODULE, {revoke, Token}).
call(Token, Name, Args) -> gen_server:call(?MODULE, {tool, Token, Name, Args}, 10000).
resolve(Id, Answer, Actor) -> gen_server:call(?MODULE, {resolve, Id, Answer, Actor}).
claim_question(Id, ProjectId, MaxQuestions, Timeout) ->
    gen_server:call(?MODULE, {claim_question, Id, ProjectId, MaxQuestions, Timeout}).
finish_question(Id, Version, Result) ->
    gen_server:call(?MODULE, {finish_question, Id, Version, Result}).
requests(ProjectId) -> [item_map(I) || I <- items(ProjectId), I#context_item.kind =/= finding].
%% Internal planner callers supply their already captured repository snapshot.
shared(ProjectId, Snapshot, Limit) when is_map(Snapshot), is_integer(Limit), Limit > 0, Limit =< 20 ->
    Available = lists:reverse(items(ProjectId)),
    Page = [item_map(I) || I <- lists:sublist(Available, Limit)],
    #{items => loom_finding_applicability:annotate(Page, Snapshot), truncated => length(Available) > Limit}.
pending(TaskId) ->
    [I#context_item.id || I <- loom_store:list(context_items),
        I#context_item.task_id =:= TaskId, I#context_item.blocking, I#context_item.status =:= pending].

init([]) -> self() ! recover_questions, {ok, #{}}.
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
handle_call({claim_question, Id, ProjectId, Max, Timeout}, {Owner, _}, State)
  when is_integer(Max), Max > 0, Max =< 100,
       is_integer(Timeout), Timeout > 0, Timeout =< 300000 ->
    case claim_question_record(Id, ProjectId, Max) of
        {ok, I, Baseline} ->
            Version = I#context_item.event_id,
            Scope = #{kind => clarification, owner => Owner, version => Version, baseline => Baseline,
                      expires => now_ms() + Timeout,
                      monitor => erlang:monitor(process, Owner),
                      timer => erlang:send_after(Timeout, self(), {question_timeout, Id, Version})},
            {reply, {ok, item_map(I)}, State#{{clarification, Id} => Scope}};
        Error -> {reply, Error, State}
    end;
handle_call({finish_question, Id, Version, Result}, {Owner, _}, State) ->
    case maps:find({clarification, Id}, State) of
        {ok, #{owner := Owner, version := Version, baseline := Baseline, expires := Until}} ->
            Reply = case Until > now_ms() of
                true -> finish_question_record(Id, Version, Baseline, Result);
                false ->
                    escalate_question(Id, <<"Planner clarification timed out">>),
                    {error, stale_planner_answer}
            end,
            {reply, Reply, remove({clarification, Id}, State)};
        _ -> {reply, {error, stale_planner_answer}, State}
    end;
handle_call({resolve, Id, Answer, Actor}, _From, State) ->
    Reply = resolve_request(Id, Answer, Actor),
    Next = case Reply of
        {ok, _} -> cancel_question_job(Id, State), remove({clarification, Id}, State);
        _ -> State
    end,
    {reply, Reply, Next};
handle_call(_, _From, State) -> {reply, {error, invalid_request}, State}.
handle_cast(_, State) -> {noreply, State}.
handle_info(recover_questions, State) ->
    %% A restarted context service cannot recover capabilities or in-flight answers.
    Records = try loom_store:list(context_items) catch error:badarg -> [] end,
    lists:foreach(fun(#context_item{id = Id, status = pending, planner_status = running}) ->
                         escalate_question(Id, <<"Clarification service restarted; operator answer required">>);
                     (_) -> ok end, Records),
    {noreply, State};
handle_info({'DOWN', Ref, process, _, _}, State) ->
    Keys = [K || {K, S} <- maps:to_list(State), maps:get(monitor, S) =:= Ref],
    lists:foreach(fun({clarification, Id}) -> escalate_question(Id, <<"Planner owner stopped">>);
                     (_) -> ok end, Keys),
    {noreply, lists:foldl(fun remove/2, State, Keys)};
handle_info({question_timeout, Id, Version}, State) ->
    case maps:find({clarification, Id}, State) of
        {ok, #{version := Version}} ->
            escalate_question(Id, <<"Planner clarification timed out">>),
            cancel_question_job(Id, State),
            {noreply, remove({clarification, Id}, State)};
        _ -> {noreply, State}
    end;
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
        {#{monitor := Ref} = Scope, Rest} ->
            erlang:demonitor(Ref, [flush]),
            case maps:find(timer, Scope) of {ok, Timer} -> erlang:cancel_timer(Timer); _ -> ok end,
            Rest;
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
    [spec(<<"loom_read_context">>, <<"Read assigned task, predecessor summaries, shared findings and question resolutions. Finding applicability checks the committed baseline only; stale or unknown claims need fresh inspection. Use next_cursor as after_id to page.">>,
          #{<<"after_id">> => #{type => <<"integer">>, minimum => 0},
            <<"limit">> => #{type => <<"integer">>, minimum => 1, maximum => 20}}, []),
     spec(<<"loom_publish_finding">>, <<"Record a discovery with its source Git revision. Reuse the same idempotency key only for an identical retry.">>,
          #{<<"summary">> => text(512), <<"details">> => text(4096), <<"source_revision">> => Revision,
            <<"idempotency_key">> => Key}, [<<"summary">>, <<"source_revision">>, <<"idempotency_key">>]),
     spec(<<"loom_ask_question">>, <<"Ask for clarification. recipient defaults to operator; planner is for blocking technical questions grounded in the existing objective or code. Permissions, scope changes and product decisions require the operator. Finish your turn after a blocking question; pending is not approval.">>,
          #{<<"question">> => text(2048), <<"blocking">> => #{type => <<"boolean">>}, <<"idempotency_key">> => Key,
            <<"recipient">> => (text(8))#{enum => [<<"operator">>, <<"planner">>]}},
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
    lists:member(V, maps:get(enum, S, [V])) andalso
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
    Baseline = fallback(E#execution.base_commit, T#task.base_commit),
    Snapshot = #{repo_path => fallback(E#execution.worktree, T#task.worktree), baseline_revision => Baseline},
    Context = loom_finding_applicability:annotate([item_map(I) || I <- Page], Snapshot),
    ok = loom_store:append_event(#event{id = loom_store:next_event_id(), project_id = T#task.project_id,
        task_id = T#task.id, type = context_read, at = erlang:system_time(second),
        payload = #{execution_id => E#execution.id, item_ids => [I#context_item.id || I <- Page],
                    baseline_revision => nullable(Baseline),
                    finding_applicability => [maps:with([id, applicability], I) || I <- Context,
                                               maps:is_key(applicability, I)]}}),
    {ok, #{task_id => T#task.id, project_id => T#task.project_id,
           baseline_revision => nullable(Baseline), branch => nullable(T#task.branch),
           title => bounded(T#task.title, 1024), description => bounded(T#task.description, 8192),
           predecessors => Predecessors, predecessors_truncated => length(T#task.dependencies) > 20,
           items => Context, next_cursor => Next, truncated => More}};
operation(<<"loom_ask_question">>, #{<<"recipient">> := <<"planner">>, <<"blocking">> := false}, _, _) ->
    {error, planner_question_must_block};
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
                recipient = case maps:get(<<"recipient">>, Args, <<"operator">>) of
                    <<"planner">> -> planner; _ -> operator end,
                at = erlang:system_time(second), event_id = loom_store:next_event_id()},
            ok = loom_store:put(context_items, I), event(I, context_recorded),
            case Kind of finding -> ok; _ -> loom_notification_service:publish(context_requested, T#task.project_id, T#task.id) end,
            {ok, item_map(I)}
    end.

cancel_question_job(Id, State) ->
    case maps:find({clarification, Id}, State) of
        {ok, #{owner := Owner, version := Version}} -> Owner ! {question_invalidated, Id, Version};
        _ -> ok
    end.

claim_question_record(Id, ProjectId, Max) ->
    case loom_store:get(context_items, Id) of
        {ok, I = #context_item{project_id = ProjectId, kind = question, recipient = planner,
                              blocking = true, status = pending, planner_status = unattempted}} ->
            Count = length([Q || Q <- items(ProjectId), Q#context_item.planner_status =/= unattempted]),
            case {question_baseline(I), Count < Max} of
                {{ok, Baseline}, true} ->
                    Started = I#context_item{planner_status = running, event_id = loom_store:next_event_id(),
                                            planner_evidence = #{baseline_revision => nullable(Baseline)}},
                    ok = loom_store:put(context_items, Started), event(Started, planner_question_started),
                    {ok, Started, Baseline};
                {_, false} ->
                    escalate_question(Id, <<"Project planner question limit reached">>),
                    {error, planner_question_limit};
                _ -> {error, task_not_waiting}
            end;
        _ -> {error, question_not_available}
    end.

question_baseline(#context_item{project_id = ProjectId, task_id = TaskId}) ->
    case {loom_store:get(projects, ProjectId), loom_store:get(tasks, TaskId)} of
        {{ok, #project{status = active}},
         {ok, #task{project_id = ProjectId, status = waiting_for_context, base_commit = Baseline}}} -> {ok, Baseline};
        _ -> {error, task_not_waiting}
    end.

finish_question_record(Id, Version, Baseline, Result) ->
    case loom_store:get(context_items, Id) of
        {ok, I = #context_item{status = pending, planner_status = running, event_id = Version}} ->
            case {question_baseline(I), loom_clarification:normalize(Result)} of
                {{ok, Baseline}, {answer, Answer}} ->
                    Resolved = I#context_item{status = resolved, answer = Answer, resolved_by = <<"planner">>,
                        planner_status = answered, event_id = loom_store:next_event_id(),
                        planner_evidence = question_evidence(Result, I#context_item.planner_evidence)},
                    ok = loom_store:put(context_items, Resolved), event(Resolved, context_resolved),
                    {ok, item_map(Resolved)};
                {{ok, Baseline}, {operator, Reason}} ->
                    escalate_question(Id, Reason), {error, operator_required};
                _ ->
                    escalate_question(Id, <<"Task or baseline changed during clarification">>),
                    {error, stale_planner_answer}
            end;
        _ -> {error, stale_planner_answer}
    end.

question_evidence({ok, Decision}, Baseline) ->
    Evidence = maps:get(planning_context, Decision, #{}),
    try is_map(Evidence) andalso iolist_size(json:encode(Evidence)) =< 8192 of
        true -> Baseline#{inspection => Evidence};
        false -> Baseline#{inspection_omitted => true}
    catch _:_ -> Baseline end.

escalate_question(Id, Reason) ->
    case loom_store:get(context_items, Id) of
        {ok, I = #context_item{status = pending}} ->
            Updated = I#context_item{recipient = operator, planner_status = escalated,
                                    planner_reason = Reason, event_id = loom_store:next_event_id()},
            ok = loom_store:put(context_items, Updated), event(Updated, planner_question_escalated),
            loom_notification_service:publish(context_requested, I#context_item.project_id, I#context_item.task_id);
        _ -> ok
    end.

resolve_request(Id, Answer, Actor) ->
    case valid_value(Answer, text(4096)) andalso valid_value(Actor, text(256)) of
        false -> {error, invalid_arguments};
        true -> case loom_store:get(context_items, Id) of
            {ok, I = #context_item{status = pending}} ->
                PlannerStatus = case I#context_item.planner_status of running -> superseded; V -> V end,
                Resolved = I#context_item{status = resolved, answer = Answer, resolved_by = Actor,
                                         planner_status = PlannerStatus,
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
      resolved_by => nullable(I#context_item.resolved_by), at => I#context_item.at, event_id => I#context_item.event_id,
      recipient => I#context_item.recipient, planner_status => I#context_item.planner_status,
      planner_reason => nullable(I#context_item.planner_reason), planner_evidence => I#context_item.planner_evidence}.
event(I, Type) -> loom_store:append_event(#event{id = I#context_item.event_id,
    project_id = I#context_item.project_id, task_id = I#context_item.task_id, type = Type,
    payload = item_map(I), at = erlang:system_time(second)}).
nullable(undefined) -> null;
nullable(V) when is_list(V) -> unicode:characters_to_binary(V);
nullable(V) -> V.
fallback(undefined, V) -> V;
fallback(V, _) -> V.
bounded(undefined, _) -> <<>>;
bounded(V, N) ->
    B = unicode:characters_to_binary(V),
    unicode:characters_to_binary(lists:sublist(unicode:characters_to_list(B), N)).
