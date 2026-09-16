%% Generic step lifecycle. Product validation/review/repair are registered operations.
-module(loom_task).
-behaviour(gen_statem).
-include_lib("loom_store/include/loom_store.hrl").
-export([start_link/1, start_link/2, start_link/3, resume_link/3, get_task/1,
    mark_ready_async/1, mark_ready/1, start_running/1, complete_running/2, fail_running/2, cancel/1]).
-export([init/1, callback_mode/0, handle_event/4, terminate/3]).
start_link(T) -> start_link(T, undefined, #{}).
start_link(T, Owner) -> start_link(T, Owner, #{}).
start_link({resume, T}, Owner, O) -> resume_link(T, Owner, O);
start_link(T, Owner, O) -> gen_statem:start_link(?MODULE, {T#task{status = waiting_dependencies}, Owner, O}, []).
resume_link(T, Owner, O) -> gen_statem:start_link(?MODULE, {T, Owner, O}, []).
get_task(P) -> gen_statem:call(P, get_task).
mark_ready_async(P) -> gen_statem:cast(P, mark_ready).
mark_ready(P) -> gen_statem:call(P, mark_ready).
start_running(P) -> gen_statem:call(P, start_running).
complete_running(P, R) -> gen_statem:call(P, {complete_running, R}).
fail_running(P, R) -> gen_statem:call(P, {fail_running, R}).
cancel(P) -> gen_statem:call(P, cancel).
callback_mode() -> [handle_event_function, state_enter].
init({T, Owner, O}) -> {ok, T#task.status, #{task => T, owner => Owner, options => O}}.
terminate(_, _, _) -> ok.
handle_event(enter, _, Status, D = #{task := T, options := O, owner := Owner}) ->
    Next = T#task{status = Status}, Store = loom_services:store(O),
    ok = loom_store:put(Store, tasks, Next),
    ok = loom_store:append_event(Store, #event{id = loom_store:next_event_id(Store),
        project_id = T#task.project_id, task_id = T#task.id, type = task_status_changed,
        payload = #{status => Status}, at = erlang:system_time(millisecond)}),
    ok = loom_store:sync(Store),
    case Owner of undefined -> ok; _ -> Owner ! {task_status, T#task.id, Status} end,
    {keep_state, D#{task => Next}};
handle_event({call, From}, get_task, _, D) -> {keep_state, D, [{reply, From, maps:get(task, D)}]};
handle_event(Type, mark_ready, waiting_dependencies, D = #{task := T}) ->
    transition(Type, case T#task.worker_type of gate -> waiting_gate; _ -> ready end, D);
handle_event(Type, start_running, ready, D) -> transition(Type, running, D);
handle_event(Type, {complete_running, #{operation_result := R} = Result}, running, D = #{task := T}) ->
    Status = case maps:get(outcome, R) of completed -> completed; failed -> failed; cancelled -> cancelled; _ -> uncertain end,
    transition(Type, Status, D#{task => T#task{execution_history = T#task.execution_history ++ [Result]}});
handle_event(Type, {fail_running, Reason}, running, D = #{task := T}) ->
    transition(Type, uncertain, D#{task => T#task{execution_history = T#task.execution_history ++ [{failed, Reason}]}});
handle_event(Type, {gate_decision, Decision}, waiting_gate, D) when Decision =:= approve; Decision =:= reject ->
    transition(Type, case Decision of approve -> completed; reject -> rejected end, D);
handle_event(Type, operation_denied, _, D) -> transition(Type, failed, D);
handle_event(Type, cancel, Status, D) ->
    case loom_workflow:terminal(Status) of true -> reply(Type, D); false -> transition(Type, cancelled, D) end;
handle_event({call, From}, _, _, D) -> {keep_state, D, [{reply, From, {error, stale_task_state}}]};
handle_event(_, _, _, D) -> {keep_state, D}.
transition({call, From}, Status, D) -> {next_state, Status, D, [{reply, From, ok}]};
transition(cast, Status, D) -> {next_state, Status, D}.
reply({call, From}, D) -> {keep_state, D, [{reply, From, ok}]};
reply(_, D) -> {keep_state, D}.
