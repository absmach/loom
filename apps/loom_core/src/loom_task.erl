%% Task state machine (PRD §27):
%%
%%   Created -> WaitingDependencies -> Ready -> Running -> Validating -> Reviewing -> Completed
%%   Running -> Failed | Cancelled
%%   Opt-in failures -> WaitingForRepair -> WaitingDependencies (revised plan) | Escalated
%%   Running -> WaitingForContext (blocking request) -> Ready (resolved, bounded retry)
%%   Reviewing -(revision_required)-> Ready (or, retry policy exhausted, EscalatedForHumanReview)
%%   Validating -(failed)-> Ready (or, exhausted, EscalatedForHumanReview)
%%   EscalatedForHumanReview -> Ready (retry) | Failed (abandon)
%%
%% Created, ValidationFailed and RevisionRequired are logged as events
%% (audit trail, PRD §28) but not visited as gen_statem states: a
%% state_enter callback is only allowed to keep the current state (no
%% next_state, no next_event) — see loom_task_tests.erl / Implementation
%% Plan Phase 2 notes. So the "created" moment is logged directly in
%% init/1 before the machine starts in WaitingDependencies, and
%% ValidationFailed/RevisionRequired are logged inline by the transition
%% that decides, via the retry policy, whether the task goes back to Ready
%% or on to EscalatedForHumanReview.
%%
%% Every real state entry is persisted to loom_store and appended to the
%% project's event log, then fanned out asynchronously to the owning
%% ProjectCoordinator (message passing, not a synchronous callback — PRD
%% §28/§33: event-driven, no shared mutable state between processes).
-module(loom_task).

-behaviour(gen_statem).

-include_lib("loom_store/include/loom_store.hrl").

-export([
    start_link/2,
    start_link/3,
    mark_ready/1,
    mark_ready_async/1,
    start_running/1,
    set_workspace/2,
    complete_running/2,
    fail_running/2,
    cancel/1,
    validation_result/2,
    validation_result/3,
    review_result/2,
    review_result/3,
    resolve_escalation/2,
    context_resolved/1,
    apply_repair/3,
    escalate_repair/3,
    update_dependencies/2,
    get_task/1
]).

-export([init/1, callback_mode/0, terminate/3]).

-export([
    waiting_dependencies/3,
    waiting_gate/3, rejected/3, uncertain/3,
    ready/3,
    running/3,
    waiting_for_context/3,
    waiting_for_repair/3,
    validating/3,
    reviewing/3,
    escalated_for_human_review/3,
    completed/3,
    failed/3,
    cancelled/3
]).

-record(tstate, {options = #{}, task :: #task{}, owner :: pid() | undefined}).

%% ---------------------------------------------------------------------
%% API
%% ---------------------------------------------------------------------

start_link(Task, Owner) -> start_link(Task, Owner, #{}).
start_link(Task = #task{}, Owner, Options) ->
    gen_statem:start_link(?MODULE, {new, Task, Owner, Options}, []);
start_link({resume, Task = #task{}}, Owner, Options) ->
    gen_statem:start_link(?MODULE, {resume, Task, Owner, Options}, []).

mark_ready(Pid) -> gen_statem:call(Pid, mark_ready).

%% Fire-and-forget variant for the owning ProjectCoordinator: it evaluates
%% readiness from inside its own handle_info, so a blocking call back into
%% a task it owns risks wedging its single process. Status is observed via
%% the existing async {task_status, TaskId, Status} notification instead.
mark_ready_async(Pid) -> gen_statem:cast(Pid, mark_ready).

start_running(Pid) -> gen_statem:call(Pid, start_running).

set_workspace(Pid, PreparedTask) -> gen_statem:call(Pid, {set_workspace, PreparedTask}).

complete_running(Pid, ExecutionResult) -> gen_statem:call(Pid, {complete_running, ExecutionResult}).

fail_running(Pid, Reason) -> gen_statem:call(Pid, {fail_running, Reason}).

cancel(Pid) -> gen_statem:call(Pid, cancel).

%% Result :: succeeded | failed
validation_result(Pid, Result) -> validation_result(Pid, Result, #{}).

validation_result(Pid, Result, Details) -> gen_statem:call(Pid, {validation_result, Result, Details}).

%% Verdict :: accept | reject | revision_required
review_result(Pid, Verdict) -> review_result(Pid, Verdict, #{}).

review_result(Pid, Verdict, Details) -> gen_statem:call(Pid, {review_result, Verdict, Details}).

%% Resolution :: retry | abandon
resolve_escalation(Pid, Resolution) -> gen_statem:call(Pid, {resolve, Resolution}).

get_task(Pid) -> gen_statem:call(Pid, get_task).
context_resolved(Pid) -> gen_statem:cast(Pid, context_resolved).
apply_repair(Pid, Version, Entry) -> gen_statem:call(Pid, {apply_repair, Version, Entry}).
escalate_repair(Pid, Version, Reason) -> gen_statem:call(Pid, {escalate_repair, Version, Reason}).
update_dependencies(Pid, Dependencies) -> gen_statem:call(Pid, {update_dependencies, Dependencies}).

%% ---------------------------------------------------------------------
%% gen_statem callbacks
%% ---------------------------------------------------------------------

callback_mode() -> [state_functions, state_enter].

init({new, Task, Owner, Options}) ->
    Task0 = Task#task{status = created},
    ok = loom_store:put(loom_services:store(Options), tasks, Task0),
    ok = loom_store:append_event(loom_services:store(Options), #event{
        id = loom_store:next_event_id(loom_services:store(Options)),
        project_id = Task0#task.project_id,
        task_id = Task0#task.id,
        type = task_created,
        payload = #{status => created},
        at = erlang:system_time(second)
    }),
    {ok, waiting_dependencies, #tstate{task = Task0, owner = Owner, options = Options}};
%% Every real (persisted) status is one of this module's own state-function
%% names -- `created` is only ever a transient value inside the `new` clause
%% above, overwritten before anything else can read it back from the store --
%% so starting directly in Task#task.status is a safe, total dispatch. The
%% target state's own `enter` clause (state_enter is in callback_mode/0)
%% re-persists and notifies the owner exactly as a fresh transition would,
%% which is what lets the scheduler/review/repair/question/acceptance
%% coordinators react correctly with no changes of their own: they already
%% respond to a task's current status, not to how it got there.
init({resume, Task, Owner, Options}) ->
    {ok, Task#task.status, #tstate{task = Task, owner = Owner, options = Options}}.

terminate(_Reason, _State, _Data) -> ok.

waiting_dependencies(enter, _Old, Data) ->
    {keep_state, persist_and_log(Data, waiting_dependencies)};
waiting_dependencies({call, From}, {update_dependencies, Dependencies}, Data = #tstate{task = Task}) ->
    Task1 = Task#task{dependencies = Dependencies},
    ok = loom_store:put(loom_services:store(Data#tstate.options), tasks, Task1),
    {keep_state, Data#tstate{task = Task1}, [{reply, From, ok}]};
waiting_dependencies({call, From}, mark_ready, Data) ->
    {next_state, ready_state(Data), Data, [{reply, From, ok}]};
waiting_dependencies(cast, mark_ready, Data) ->
    {next_state, ready_state(Data), Data};
waiting_dependencies(EventType, EventContent, Data) ->
    common(EventType, EventContent, Data).

ready(enter, _Old, Data) ->
    {keep_state, persist_and_log(Data, ready)};
ready({call, From}, start_running, Data) ->
    {next_state, running, Data, [{reply, From, ok}]};
ready({call, From}, {set_workspace, PreparedTask}, Data = #tstate{task = Task}) ->
    Task1 = Task#task{
        base_commit = PreparedTask#task.base_commit,
        branch = PreparedTask#task.branch,
        worktree = PreparedTask#task.worktree
    },
    ok = loom_store:put(loom_services:store(Data#tstate.options), tasks, Task1),
    {keep_state, Data#tstate{task = Task1}, [{reply, From, ok}]};
ready({call, From}, cancel, Data) ->
    {next_state, cancelled, Data, [{reply, From, ok}]};
ready(EventType, EventContent, Data) ->
    common(EventType, EventContent, Data).

running(enter, _Old, Data) ->
    {keep_state, persist_and_log(Data, running)};
running({call, From}, {complete_running, #{operation_result := Result} = ExecResult},
        Data = #tstate{task = Task, options = #{profile := embedded}}) ->
    Next = case maps:get(outcome, Result) of
        completed -> completed; failed -> failed; cancelled -> cancelled; _ -> uncertain
    end,
    {next_state, Next, Data#tstate{task = Task#task{execution_history = Task#task.execution_history ++ [ExecResult]}}, [{reply, From, ok}]};
running({call, From}, {complete_running, ExecResult}, Data = #tstate{task = Task}) ->
    Task1 = Task#task{execution_history = Task#task.execution_history ++ [ExecResult]},
    Next = case loom_services:context_call(Data#tstate.options, pending, [Task#task.id]) of [] -> validating; _ -> waiting_for_context end,
    {next_state, Next, Data#tstate{task = Task1}, [{reply, From, ok}]};
running({call, From}, {fail_running, Reason}, Data = #tstate{task = Task, options = #{profile := embedded}}) ->
    {next_state, uncertain, Data#tstate{task = Task#task{execution_history = Task#task.execution_history ++ [{failed, Reason}]}}, [{reply, From, ok}]};
running({call, From}, {fail_running, Reason}, Data = #tstate{task = Task}) ->
    Task1 = Task#task{execution_history = Task#task.execution_history ++ [{failed, Reason}]},
    {Next, Data1} = failure_next(Data#tstate{task = Task1}, execution, failed),
    {next_state, Next, Data1, [{reply, From, ok}]};
running({call, From}, cancel, Data) ->
    {next_state, cancelled, Data, [{reply, From, ok}]};
running(EventType, EventContent, Data) ->
    common(EventType, EventContent, Data).

waiting_for_context(enter, _Old, Data) ->
    %% Recheck after entry to close the race with operator resolution.
    self() ! context_resolved,
    {keep_state, persist_and_log(Data, waiting_for_context)};
waiting_for_context({call, From}, cancel, Data) ->
    {next_state, cancelled, Data, [{reply, From, ok}]};
waiting_for_context(Type, context_resolved, Data = #tstate{task = Task}) when Type =:= cast; Type =:= info ->
    case loom_services:context_call(Data#tstate.options, pending, [Task#task.id]) of
        [] ->
            {Next, Data1} = retry_or_escalate(Data),
            {next_state, Next, Data1};
        _ -> {keep_state, Data}
    end;
waiting_for_context(Type, Content, Data) -> common(Type, Content, Data).

waiting_for_repair(enter, _Old, Data) ->
    {keep_state, persist_and_log(Data, waiting_for_repair)};
waiting_for_repair({call, From}, cancel, Data) ->
    {next_state, cancelled, Data, [{reply, From, ok}]};
waiting_for_repair({call, From}, {apply_repair, Version, Entry}, Data = #tstate{task = Task})
  when length(Task#task.repair_history) =:= Version ->
    Task1 = Task#task{repair_instructions = maps:get(instructions, Entry),
                     repair_history = Task#task.repair_history ++ [Entry#{status => applied}]},
    {next_state, waiting_dependencies, Data#tstate{task = Task1}, [{reply, From, ok}]};
waiting_for_repair({call, From}, {escalate_repair, Version, Reason}, Data = #tstate{task = Task})
  when length(Task#task.repair_history) =:= Version ->
    Entry = #{status => escalated, reason => Reason, at => erlang:system_time(second)},
    Task1 = Task#task{repair_history = Task#task.repair_history ++ [Entry]},
    {next_state, escalated_for_human_review, Data#tstate{task = Task1}, [{reply, From, ok}]};
waiting_for_repair(Type, Content, Data) -> common(Type, Content, Data).

validating(enter, _Old, Data) ->
    {keep_state, persist_and_log(Data, validating)};
validating({call, From}, {validation_result, succeeded}, Data) ->
    validating({call, From}, {validation_result, succeeded, #{}}, Data);
validating({call, From}, {validation_result, failed}, Data) ->
    validating({call, From}, {validation_result, failed, #{}}, Data);
validating({call, From}, {validation_result, succeeded, Details}, Data) ->
    Data1 = record_validation(Data, succeeded, Details),
    {next_state, reviewing, Data1, [{reply, From, ok}]};
validating({call, From}, {validation_result, failed, Details}, Data) ->
    Data1 = record_validation(Data, failed, Details),
    {NextState, Data2} = failure_next(Data1, validation, retry),
    {next_state, NextState, Data2, [{reply, From, ok}]};
validating(EventType, EventContent, Data) ->
    common(EventType, EventContent, Data).

reviewing(enter, _Old, Data) ->
    {keep_state, persist_and_log(Data, reviewing)};
reviewing({call, From}, {review_result, accept}, Data) ->
    reviewing({call, From}, {review_result, accept, #{}}, Data);
reviewing({call, From}, {review_result, reject}, Data) ->
    reviewing({call, From}, {review_result, reject, #{}}, Data);
reviewing({call, From}, {review_result, revision_required}, Data) ->
    reviewing({call, From}, {review_result, revision_required, #{}}, Data);
reviewing({call, From}, {review_result, accept, Details}, Data) ->
    Data1 = record_review(Data, accept, Details),
    {next_state, completed, Data1, [{reply, From, ok}]};
reviewing({call, From}, {review_result, reject, Details}, Data) ->
    Data1 = record_review(Data, reject, Details),
    {Next, Data2} = failure_next(Data1, review, failed),
    {next_state, Next, Data2, [{reply, From, ok}]};
reviewing({call, From}, {review_result, revision_required, Details}, Data) ->
    Data1 = record_review(Data, revision_required, Details),
    {NextState, Data2} = failure_next(Data1, review, retry),
    {next_state, NextState, Data2, [{reply, From, ok}]};
reviewing(EventType, EventContent, Data) ->
    common(EventType, EventContent, Data).

escalated_for_human_review(enter, _Old, Data) ->
    {keep_state, persist_and_log(Data, escalated_for_human_review)};
escalated_for_human_review({call, From}, {resolve, retry}, Data) ->
    {next_state, ready, reset_attempts(Data), [{reply, From, ok}]};
escalated_for_human_review({call, From}, {resolve, abandon}, Data) ->
    {next_state, failed, Data, [{reply, From, ok}]};
escalated_for_human_review(EventType, EventContent, Data) ->
    common(EventType, EventContent, Data).

completed(enter, _Old, Data) ->
    {keep_state, persist_and_log(Data, completed)};
completed(EventType, EventContent, Data) ->
    common(EventType, EventContent, Data).

failed(enter, _Old, Data) ->
    {keep_state, persist_and_log(Data, failed)};
failed(EventType, EventContent, Data) ->
    common(EventType, EventContent, Data).

cancelled(enter, _Old, Data) ->
    {keep_state, persist_and_log(Data, cancelled)};
cancelled(EventType, EventContent, Data) ->
    common(EventType, EventContent, Data).

%% ---------------------------------------------------------------------
%% Internal
%% ---------------------------------------------------------------------

ready_state(#tstate{task = #task{worker_type = gate}, options = #{profile := embedded}}) -> waiting_gate;
ready_state(_) -> ready.
waiting_gate(enter, _, Data) -> {keep_state, persist_and_log(Data, waiting_gate)};
waiting_gate({call, From}, {gate_decision, Decision}, Data) ->
    Next = case Decision of approve -> completed; reject -> rejected end,
    {next_state, Next, Data, [{reply, From, ok}]};
waiting_gate(Type, Content, Data) -> common(Type, Content, Data).
rejected(enter, _, Data) -> {keep_state, persist_and_log(Data, rejected)};
rejected(Type, Content, Data) -> common(Type, Content, Data).
uncertain(enter, _, Data) -> {keep_state, persist_and_log(Data, uncertain)};
uncertain(Type, Content, Data) -> common(Type, Content, Data).

common({call, From}, operation_denied, Data = #tstate{options = #{profile := embedded}}) ->
    {next_state, failed, Data, [{reply, From, ok}]};
common({call, From}, cancel, Data = #tstate{options = #{profile := embedded}, task = Task}) ->
    case loom_workflow:terminal(Task#task.status) of
        true -> {keep_state, Data, [{reply, From, ok}]};
        false -> {next_state, cancelled, Data, [{reply, From, ok}]}
    end;

common({call, From}, get_task, Data = #tstate{task = Task}) ->
    {keep_state, Data, [{reply, From, Task}]};
common({call, From}, _Content, Data) ->
    {keep_state, Data, [{reply, From, {error, stale_task_state}}]};
common(_EventType, _EventContent, Data) ->
    {keep_state, Data}.

failure_next(Data = #tstate{task = Task}, Phase, Legacy) ->
    case maps:get(automatic_repair, Task#task.retry_policy, false) of
        false when Legacy =:= retry -> retry_or_escalate(Data);
        false -> {Legacy, Data};
        true ->
            {Next, Data1 = #tstate{task = Task1}} = retry_or_escalate(Data),
            {Status, Entry} = case Next of
                ready -> {waiting_for_repair, #{status => requested, phase => Phase}};
                _ -> {Next, #{status => escalated, phase => Phase, reason => retry_policy_exhausted}}
            end,
            History = Task1#task.repair_history ++ [Entry#{at => erlang:system_time(second)}],
            {Status, Data1#tstate{task = Task1#task{repair_history = History}}}
    end.

retry_or_escalate(Data = #tstate{task = Task = #task{retry_policy = RP}}) ->
    Attempts = maps:get(attempts, RP, 0) + 1,
    Max = maps:get(max_attempts, RP, 3),
    RP1 = RP#{attempts => Attempts},
    Task1 = Task#task{retry_policy = RP1},
    Data1 = Data#tstate{task = Task1},
    case Attempts >= Max of
        true -> {escalated_for_human_review, Data1};
        false -> {ready, Data1}
    end.

reset_attempts(Data = #tstate{task = Task = #task{retry_policy = RP}}) ->
    Data#tstate{task = Task#task{retry_policy = RP#{attempts => 0}}}.

record_validation(Data = #tstate{task = Task}, Status, Details) ->
    Entry = #{status => Status, result => Details, at => erlang:system_time(second)},
    Task1 = Task#task{validation_history = Task#task.validation_history ++ [Entry]},
    EventType = case Status of succeeded -> validation_succeeded; failed -> validation_failed end,
    ok = loom_store:append_event(loom_services:store(Data#tstate.options), #event{
        id = loom_store:next_event_id(loom_services:store(Data#tstate.options)),
        project_id = Task1#task.project_id,
        task_id = Task1#task.id,
        type = EventType,
        payload = #{result => Details},
        at = erlang:system_time(second)
    }),
    Data#tstate{task = Task1}.

record_review(Data = #tstate{task = Task}, Verdict, Details) ->
    Entry = #{verdict => Verdict, result => Details, at => erlang:system_time(second)},
    Task1 = Task#task{review_history = Task#task.review_history ++ [Entry]},
    EventType = case Verdict of
        accept -> review_accepted;
        reject -> review_rejected;
        revision_required -> revision_required
    end,
    ok = loom_store:append_event(loom_services:store(Data#tstate.options), #event{
        id = loom_store:next_event_id(loom_services:store(Data#tstate.options)),
        project_id = Task1#task.project_id,
        task_id = Task1#task.id,
        type = EventType,
        payload = #{result => Details},
        at = erlang:system_time(second)
    }),
    Data#tstate{task = Task1}.

persist_and_log(Data = #tstate{task = Task}, State) ->
    Task1 = Task#task{status = State},
    ok = loom_store:put(loom_services:store(Data#tstate.options), tasks, Task1),
    Event = #event{
        id = loom_store:next_event_id(loom_services:store(Data#tstate.options)),
        project_id = Task1#task.project_id,
        task_id = Task1#task.id,
        type = event_type_for(State),
        payload = #{status => State},
        at = erlang:system_time(second)
    },
    ok = loom_store:append_event(loom_services:store(Data#tstate.options), Event),
    maybe_notify(Data#tstate.options, Task1, State),
    Data1 = Data#tstate{task = Task1},
    notify_owner(Data1, State),
    Data1.

maybe_notify(Services, Task, escalated_for_human_review) ->
    loom_services:publish(Services, escalated_for_human_review, Task#task.project_id, Task#task.id);
maybe_notify(_Services, _Task, _State) ->
    ok.

notify_owner(#tstate{owner = undefined}, _State) ->
    ok;
notify_owner(#tstate{task = Task, owner = Owner}, State) ->
    Owner ! {task_status, Task#task.id, State},
    ok.

event_type_for(ready) -> task_ready;
event_type_for(running) -> task_started;
event_type_for(completed) -> task_completed;
event_type_for(failed) -> task_failed;
event_type_for(escalated_for_human_review) -> escalated_for_human_review;
event_type_for(_) -> task_status_changed.
