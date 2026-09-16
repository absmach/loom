%% Serialized domain boundary for execution-scoped MCP communication.
%% Capabilities exist only in this process; records use the configured store.
-module(loom_context).
-behaviour(gen_server).
-include("loom_code_store.hrl").
-export([start_link/0, issue/3, issue_planning/3, finish_planning/1,
         revoke/1, call/3, requests/1, resolve/3, pending/1,
         claim_question/4, finish_question/3, shared/3]).
-export([call_routed/4, start_link/2, requests/2, shared/4, pending/2, issue/4, issue_planning/4, finish_planning/2, revoke/2, call/4, resolve/4, claim_question/5, finish_question/4]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

start_link() -> start_link(?MODULE, #{}).
start_link(unregistered, Options) -> gen_server:start_link(?MODULE, Options, []);
start_link(Name, Options) when is_atom(Name) -> gen_server:start_link({local, Name}, ?MODULE, Options, []).
issue(ExecutionId, Owner, TtlMs) -> issue(?MODULE, ExecutionId, Owner, TtlMs).
issue(Server, ExecutionId, Owner, TtlMs) -> gen_server:call(loom_code_services:resolve(Server), {issue, ExecutionId, Owner, TtlMs}).
issue_planning(Snapshot, Owner, Limits) -> issue_planning(?MODULE, Snapshot, Owner, Limits).
issue_planning(Server, Snapshot, Owner, Limits) -> gen_server:call(loom_code_services:resolve(Server), {issue_planning, Snapshot, Owner, Limits}).
finish_planning(Token) -> finish_planning(?MODULE, Token).
finish_planning(Server, Token) -> gen_server:call(loom_code_services:resolve(Server), {finish_planning, Token}).
revoke(Token) -> revoke(?MODULE, Token).
revoke(Server, Token) -> gen_server:call(loom_code_services:resolve(Server), {revoke, Token}).
call(Token, Name, Args) -> call(?MODULE, Token, Name, Args).
call(Server, Token, Name, Args) -> gen_server:call(loom_code_services:resolve(Server), {tool, Token, Name, Args}, 10000).
resolve(Id, Answer, Actor) -> resolve(?MODULE, Id, Answer, Actor).
resolve(Server, Id, Answer, Actor) -> gen_server:call(loom_code_services:resolve(Server), {resolve, Id, Answer, Actor}).
claim_question(Id, ProjectId, MaxQuestions, Timeout) -> claim_question(?MODULE, Id, ProjectId, MaxQuestions, Timeout).
claim_question(Server, Id, ProjectId, MaxQuestions, Timeout) -> gen_server:call(loom_code_services:resolve(Server), {claim_question, Id, ProjectId, MaxQuestions, Timeout}).
finish_question(Id, Version, Result) -> finish_question(?MODULE, Id, Version, Result).
finish_question(Server, Id, Version, Result) -> gen_server:call(loom_code_services:resolve(Server), {finish_question, Id, Version, Result}).
requests(ProjectId) -> requests_in(#{}, ProjectId).
requests(Server, ProjectId) -> gen_server:call(loom_code_services:resolve(Server), {requests, ProjectId}).
shared(ProjectId, Snapshot, Limit) -> shared_in(#{}, ProjectId, Snapshot, Limit).
shared(Server, ProjectId, Snapshot, Limit) ->
    gen_server:call(loom_code_services:resolve(Server), {shared, ProjectId, Snapshot, Limit}).
pending(TaskId) -> pending_in(#{}, TaskId).
pending(Server, TaskId) -> gen_server:call(loom_code_services:resolve(Server), {pending, TaskId}).

requests_in(Deps, ProjectId) -> [item_map(I) || I <- items(Deps, ProjectId), I#context_item.kind =/= finding].
shared_in(Deps, ProjectId, Snapshot, Limit) when is_map(Snapshot), is_integer(Limit), Limit > 0, Limit =< 20 ->
    Available = lists:reverse(items(Deps, ProjectId)),
    Page = [item_map(I) || I <- lists:sublist(Available, Limit)],
    #{items => loom_finding_applicability:annotate(Page, Snapshot), truncated => length(Available) > Limit}.
pending_in(Deps, TaskId) ->
    [I#context_item.id || I <- loom_code_store:list(loom_code_services:store(Deps), context_items),
        I#context_item.task_id =:= TaskId, I#context_item.blocking, I#context_item.status =:= pending].

init(Options) -> self() ! recover_questions, {ok, #{scopes => #{}, dependencies => Options}}.
handle_call(Message, From, State = #{scopes := Scopes, dependencies := Deps}) ->
    {reply, Reply, Next} = context_call(Deps, Message, From, Scopes),
    {reply, Reply, State#{scopes := Next}}.
handle_cast(_, State) -> {noreply, State}.
handle_info(Message, State = #{scopes := Scopes, dependencies := Deps}) ->
    {noreply, Next} = context_info(Deps, Message, Scopes),
    {noreply, State#{scopes := Next}}.

context_call(Deps, {requests, ProjectId}, _, State) -> {reply, requests_in(Deps, ProjectId), State};
context_call(Deps, {shared, ProjectId, Snapshot, Limit}, _, State) -> {reply, shared_in(Deps, ProjectId, Snapshot, Limit), State};
context_call(Deps, {pending, TaskId}, _, State) -> {reply, pending_in(Deps, TaskId), State};
context_call(_Deps, {issue_planning, Snapshot, Owner, Limits0}, _From, State) when is_pid(Owner), is_map(Limits0) ->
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
context_call(_Deps, {finish_planning, Token}, {Owner, _}, State) ->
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
context_call(Deps, {issue, Id, Owner, Ttl}, _From, State) when is_pid(Owner), is_integer(Ttl), Ttl > 0, Ttl =< 3600000 ->
    case active_execution(Deps, Id, [queued, running]) of
        {ok, E, _} ->
            Token = binary:encode_hex(crypto:strong_rand_bytes(32)),
            Scope = #{execution => E#execution.id, expires => now_ms() + Ttl,
                      monitor => erlang:monitor(process, Owner)},
            {reply, {ok, Token}, maps:put(hash(Token), Scope, State)};
        Error -> {reply, Error, State}
    end;
context_call(_Deps, {revoke, Token}, _From, State) ->
    {reply, ok, remove(hash(Token), State)};
context_call(Deps, {tool, Token, Name, Args}, _From, State) ->
    case maps:find(hash(Token), State) of
        {ok, S = #{kind := planning}} ->
            {Reply, Updated} = planning_call(Name, Args, S),
            {reply, Reply, maps:put(hash(Token), Updated, State)};
        _ ->
            Reply = case authorized(Deps, Token, State) of
                {ok, E, T} -> dispatch(Deps, Name, Args, E, T);
                Error -> Error
            end,
            {reply, Reply, State}
    end;
context_call(Deps, {claim_question, Id, ProjectId, Max, Timeout}, {Owner, _}, State)
  when is_integer(Max), Max > 0, Max =< 100,
       is_integer(Timeout), Timeout > 0, Timeout =< 300000 ->
    case claim_question_record(Deps, Id, ProjectId, Max) of
        {ok, I, Baseline} ->
            Version = I#context_item.event_id,
            Scope = #{kind => clarification, owner => Owner, version => Version, baseline => Baseline,
                      expires => now_ms() + Timeout,
                      monitor => erlang:monitor(process, Owner),
                      timer => erlang:send_after(Timeout, self(), {question_timeout, Id, Version})},
            {reply, {ok, item_map(I)}, State#{{clarification, Id} => Scope}};
        Error -> {reply, Error, State}
    end;
context_call(Deps, {finish_question, Id, Version, Result}, {Owner, _}, State) ->
    case maps:find({clarification, Id}, State) of
        {ok, #{owner := Owner, version := Version, baseline := Baseline, expires := Until}} ->
            Reply = case Until > now_ms() of
                true -> finish_question_record(Deps, Id, Version, Baseline, Result);
                false ->
                    escalate_question(Deps, Id, <<"Planner clarification timed out">>),
                    {error, stale_planner_answer}
            end,
            {reply, Reply, remove({clarification, Id}, State)};
        _ -> {reply, {error, stale_planner_answer}, State}
    end;
context_call(Deps, {resolve, Id, Answer, Actor}, _From, State) ->
    Reply = resolve_request(Deps, Id, Answer, Actor),
    Next = case Reply of
        {ok, _} -> cancel_question_job(Id, State), remove({clarification, Id}, State);
        _ -> State
    end,
    {reply, Reply, Next};
context_call(_Deps, _, _From, State) -> {reply, {error, invalid_request}, State}.
context_info(Deps, recover_questions, State) ->
    %% A restarted context service cannot recover capabilities or in-flight answers.
    Records = try loom_code_store:list(loom_code_services:store(Deps), context_items) catch error:badarg -> [] end,
    lists:foreach(fun(#context_item{id = Id, status = pending, planner_status = running}) ->
                         escalate_question(Deps, Id, <<"Clarification service restarted; operator answer required">>);
                     (_) -> ok end, Records),
    {noreply, State};
context_info(Deps, {'DOWN', Ref, process, _, _}, State) ->
    Keys = [K || {K, S} <- maps:to_list(State), maps:get(monitor, S) =:= Ref],
    lists:foreach(fun({clarification, Id}) -> escalate_question(Deps, Id, <<"Planner owner stopped">>);
                     (_) -> ok end, Keys),
    {noreply, lists:foldl(fun remove/2, State, Keys)};
context_info(Deps, {question_timeout, Id, Version}, State) ->
    case maps:find({clarification, Id}, State) of
        {ok, #{version := Version}} ->
            escalate_question(Deps, Id, <<"Planner clarification timed out">>),
            cancel_question_job(Id, State),
            {noreply, remove({clarification, Id}, State)};
        _ -> {noreply, State}
    end;
context_info(_Deps, _, State) -> {noreply, State}.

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
authorized(Deps, Token, State) ->
    case maps:find(hash(Token), State) of
        {ok, #{execution := Id, expires := Until}} ->
            case Until > now_ms() of
                true -> active_execution(Deps, Id, [running]);
                false -> {error, expired_scope}
            end;
        error -> {error, unauthorized}
    end.
active_execution(Deps, Id, Allowed) ->
    case loom_code_store:get(loom_code_services:store(Deps), executions, Id) of
        {ok, E} ->
            case {lists:member(E#execution.status, Allowed), loom_code_store:get(loom_code_services:store(Deps), tasks, E#execution.task_id),
                  loom_code_store:get(loom_code_services:store(Deps), projects, E#execution.project_id)} of
                {true, {ok, T = #task{status = running}}, {ok, #project{status = active}}}
                  when T#task.project_id =:= E#execution.project_id -> {ok, E, T};
                _ -> {error, stale_execution}
            end;
        _ -> {error, stale_execution}
    end.

dispatch(_Deps, <<"tools/list">>, Args, _, _) when Args =:= #{} -> {ok, #{tools => tools()}};
dispatch(Deps, Name, Args, E, T) when is_map(Args) ->
    case [Spec || Spec = #{name := N} <- tools(), N =:= Name] of
        [#{inputSchema := Schema}] ->
            case valid(Args, Schema) of
                true -> operation(Deps, Name, Args, E, T);
                false -> {error, invalid_arguments}
            end;
        [] -> {error, unknown_tool}
    end;
dispatch(_Deps, _, _, _, _) -> {error, invalid_arguments}.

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

operation(Deps, <<"loom_read_context">>, Args, E, T) ->
    After = maps:get(<<"after_id">>, Args, 0), Limit = maps:get(<<"limit">>, Args, 10),
    Available = [I || I <- items(Deps, T#task.project_id), I#context_item.event_id > After],
    Page = lists:sublist(Available, Limit), More = length(Available) > Limit,
    Next = case {More, Page} of {true, [_|_]} -> (lists:last(Page))#context_item.event_id; _ -> null end,
    Predecessors = [#{id => P#task.id, status => P#task.status, baseline_revision => nullable(P#task.base_commit)}
        || Id <- lists:sublist(T#task.dependencies, 20), {ok, P} <- [loom_code_store:get(loom_code_services:store(Deps), tasks, Id)],
           P#task.project_id =:= T#task.project_id],
    Baseline = fallback(E#execution.base_commit, T#task.base_commit),
    Snapshot = #{repo_path => fallback(E#execution.worktree, T#task.worktree), baseline_revision => Baseline},
    Context = loom_finding_applicability:annotate([item_map(I) || I <- Page], Snapshot),
    ok = loom_code_store:append_event(loom_code_services:store(Deps), #event{id = loom_code_store:next_event_id(loom_code_services:store(Deps)), project_id = T#task.project_id,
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
operation(_Deps, <<"loom_ask_question">>, #{<<"recipient">> := <<"planner">>, <<"blocking">> := false}, _, _) ->
    {error, planner_question_must_block};
operation(Deps, Name, Args, E, T) ->
    Kind = case Name of <<"loom_publish_finding">> -> finding; <<"loom_ask_question">> -> question;
                       <<"loom_report_blocker">> -> blocker end,
    Key = maps:get(<<"idempotency_key">>, Args), Existing = items(Deps, T#task.project_id),
    Matches = [I || I <- Existing, I#context_item.execution_id =:= E#execution.id,
                                  I#context_item.idempotency_key =:= Key],
    case Matches of
        [#context_item{kind = Kind, data = Args} = I] -> {ok, item_map(I)};
        [_|_] -> {error, idempotency_conflict};
        [] when length(Existing) >= 1000 -> {error, context_limit_reached};
        [] ->
            Blocking = Kind =:= blocker orelse maps:get(<<"blocking">>, Args, false),
            Status = case Kind of finding -> recorded; _ -> pending end,
            I = #context_item{id = loom_code_store:next_id(loom_code_services:store(Deps), <<"context">>), project_id = T#task.project_id,
                task_id = T#task.id, execution_id = E#execution.id, kind = Kind, data = Args,
                blocking = Blocking, status = Status, idempotency_key = Key,
                recipient = case maps:get(<<"recipient">>, Args, <<"operator">>) of
                    <<"planner">> -> planner; _ -> operator end,
                at = erlang:system_time(second), event_id = loom_code_store:next_event_id(loom_code_services:store(Deps))},
            ok = loom_code_store:put(loom_code_services:store(Deps), context_items, I), event(Deps, I, context_recorded),
            case Kind of finding -> ok; _ -> loom_code_notification_service:publish(loom_code_services:notifications(Deps), context_requested, T#task.project_id, T#task.id) end,
            {ok, item_map(I)}
    end.

cancel_question_job(Id, State) ->
    case maps:find({clarification, Id}, State) of
        {ok, #{owner := Owner, version := Version}} -> Owner ! {question_invalidated, Id, Version};
        _ -> ok
    end.

claim_question_record(Deps, Id, ProjectId, Max) ->
    case loom_code_store:get(loom_code_services:store(Deps), context_items, Id) of
        {ok, I = #context_item{project_id = ProjectId, kind = question, recipient = planner,
                              blocking = true, status = pending, planner_status = unattempted}} ->
            Count = length([Q || Q <- items(Deps, ProjectId), Q#context_item.planner_status =/= unattempted]),
            case {question_baseline(Deps, I), Count < Max} of
                {{ok, Baseline}, true} ->
                    Started = I#context_item{planner_status = running, event_id = loom_code_store:next_event_id(loom_code_services:store(Deps)),
                                            planner_evidence = #{baseline_revision => nullable(Baseline)}},
                    ok = loom_code_store:put(loom_code_services:store(Deps), context_items, Started), event(Deps, Started, planner_question_started),
                    {ok, Started, Baseline};
                {_, false} ->
                    escalate_question(Deps, Id, <<"Project planner question limit reached">>),
                    {error, planner_question_limit};
                _ -> {error, task_not_waiting}
            end;
        _ -> {error, question_not_available}
    end.

question_baseline(Deps, #context_item{project_id = ProjectId, task_id = TaskId}) ->
    case {loom_code_store:get(loom_code_services:store(Deps), projects, ProjectId), loom_code_store:get(loom_code_services:store(Deps), tasks, TaskId)} of
        {{ok, #project{status = active}},
         {ok, #task{project_id = ProjectId, status = waiting_for_context, base_commit = Baseline}}} -> {ok, Baseline};
        _ -> {error, task_not_waiting}
    end.

finish_question_record(Deps, Id, Version, Baseline, Result) ->
    case loom_code_store:get(loom_code_services:store(Deps), context_items, Id) of
        {ok, I = #context_item{status = pending, planner_status = running, event_id = Version}} ->
            case {question_baseline(Deps, I), loom_clarification:normalize(Result)} of
                {{ok, Baseline}, {answer, Answer}} ->
                    Resolved = I#context_item{status = resolved, answer = Answer, resolved_by = <<"planner">>,
                        planner_status = answered, event_id = loom_code_store:next_event_id(loom_code_services:store(Deps)),
                        planner_evidence = question_evidence(Result, I#context_item.planner_evidence)},
                    ok = loom_code_store:put(loom_code_services:store(Deps), context_items, Resolved), event(Deps, Resolved, context_resolved),
                    {ok, item_map(Resolved)};
                {{ok, Baseline}, {operator, Reason}} ->
                    escalate_question(Deps, Id, Reason), {error, operator_required};
                _ ->
                    escalate_question(Deps, Id, <<"Task or baseline changed during clarification">>),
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

escalate_question(Deps, Id, Reason) ->
    case loom_code_store:get(loom_code_services:store(Deps), context_items, Id) of
        {ok, I = #context_item{status = pending}} ->
            Updated = I#context_item{recipient = operator, planner_status = escalated,
                                    planner_reason = Reason, event_id = loom_code_store:next_event_id(loom_code_services:store(Deps))},
            ok = loom_code_store:put(loom_code_services:store(Deps), context_items, Updated), event(Deps, Updated, planner_question_escalated),
            loom_code_notification_service:publish(loom_code_services:notifications(Deps), context_requested, I#context_item.project_id, I#context_item.task_id);
        _ -> ok
    end.

resolve_request(Deps, Id, Answer, Actor) ->
    case valid_value(Answer, text(4096)) andalso valid_value(Actor, text(256)) of
        false -> {error, invalid_arguments};
        true -> case loom_code_store:get(loom_code_services:store(Deps), context_items, Id) of
            {ok, I = #context_item{status = pending}} ->
                PlannerStatus = case I#context_item.planner_status of running -> superseded; V -> V end,
                Resolved = I#context_item{status = resolved, answer = Answer, resolved_by = Actor,
                                         planner_status = PlannerStatus,
                                         event_id = loom_code_store:next_event_id(loom_code_services:store(Deps))},
                ok = loom_code_store:put(loom_code_services:store(Deps), context_items, Resolved), event(Deps, Resolved, context_resolved),
                {ok, item_map(Resolved)};
            {ok, #context_item{status = resolved, answer = Answer, resolved_by = Actor} = I} -> {ok, item_map(I)};
            {ok, _} -> {error, request_not_pending};
            _ -> {error, request_not_found}
        end
    end.
items(Deps, ProjectId) ->
    lists:sort(fun(A,B) -> A#context_item.event_id < B#context_item.event_id end,
        loom_code_store:list_by(loom_code_services:store(Deps), context_items, fun(I) -> I#context_item.project_id =:= ProjectId end)).
item_map(I) ->
    #{id => I#context_item.id, project_id => I#context_item.project_id, task_id => I#context_item.task_id,
      execution_id => I#context_item.execution_id, kind => I#context_item.kind, data => I#context_item.data,
      status => I#context_item.status, blocking => I#context_item.blocking, answer => nullable(I#context_item.answer),
      resolved_by => nullable(I#context_item.resolved_by), at => I#context_item.at, event_id => I#context_item.event_id,
      recipient => I#context_item.recipient, planner_status => I#context_item.planner_status,
      planner_reason => nullable(I#context_item.planner_reason), planner_evidence => I#context_item.planner_evidence}.
event(Deps, I, Type) -> loom_code_store:append_event(loom_code_services:store(Deps), #event{id = I#context_item.event_id,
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

%% Transport locator for the trusted-node coding MCP bridge. This identifies a
%% process, not authority; every request still needs its execution capability.
call_routed(ContextPid, Token, Name, Args) when is_binary(ContextPid), byte_size(ContextPid) =< 64 ->
    try list_to_pid(binary_to_list(ContextPid)) of
        Pid ->
            case proc_lib:translate_initial_call(Pid) of
                {?MODULE, init, 1} ->
                    try call(Pid, Token, Name, Args)
                    catch exit:_ -> {error, service_unavailable} end;
                _ -> {error, service_unavailable}
            end
    catch error:badarg -> {error, invalid_context_route} end;
call_routed(_, _, _, _) -> {error, invalid_context_route}.
