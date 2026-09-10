-module(loom_tui).

-export([run/1, snapshot/1, new/2, refresh/1, update/2, render/3]).

-define(DEFAULT_WIDTH, 100).
-define(DEFAULT_HEIGHT, 40).
-define(REFRESH_MS, 1000).

run(Backend) ->
    case terminal_size() of
        {ok, Width, Height} -> run_terminal(Backend, Width, Height);
        error -> snapshot(Backend)
    end.

snapshot(Backend) ->
    case backend_call(Backend, overview, []) of
        {ok, Data} -> {ok, render(new(Backend, Data), ?DEFAULT_WIDTH, ?DEFAULT_HEIGHT)};
        {error, Reason} -> {error, Reason}
    end.

new(Backend, Data) ->
    #{
        backend => Backend,
        view => overview,
        data => Data,
        selection => 0,
        confirm => undefined,
        message => undefined
    }.

refresh(State) ->
    Backend = maps:get(backend, State),
    {Function, Arguments} = view_query(State),
    case backend_call(Backend, Function, Arguments) of
        {ok, Data} -> clamp_selection(State#{data => Data});
        {error, Reason} -> State#{message => {error, Reason}}
    end.

update(State = #{confirm := Confirm}, Key) when Confirm =/= undefined ->
    case key(Key) of
        $y -> {effect, Confirm, State#{confirm => undefined}};
        $Y -> {effect, Confirm, State#{confirm => undefined}};
        $n -> {continue, State#{confirm => undefined, message => undefined}};
        27 -> {continue, State#{confirm => undefined, message => undefined}};
        3 -> {quit, State};
        $q -> {quit, State};
        _ -> {continue, State}
    end;
update(State, Key0) ->
    case key(Key0) of
        3 -> {quit, State};
        $q -> {quit, State};
        $j -> {continue, move_selection(State, 1)};
        $k -> {continue, move_selection(State, -1)};
        $g -> {continue, State#{selection => 0}};
        $G -> {continue, State#{selection => max(0, selectable_count(State) - 1)}};
        $b -> {effect, refresh, back(State)};
        $1 -> {effect, refresh, State#{view => overview, selection => 0, message => undefined}};
        $r -> {effect, refresh, State};
        10 -> open_selected(State);
        13 -> open_selected(State);
        $a -> request_action(State, approve);
        $c -> request_action(State, cancel);
        $t -> request_action(State, retry);
        $x -> request_action(State, abandon);
        _ -> {continue, State}
    end.

render(State, Width0, Height0) ->
    Width = max(10, Width0),
    Height = max(10, Height0),
    Lines0 = [header(State, Width) | view_lines(State, Width, Height)],
    Lines1 = add_message_and_confirmation(State, Lines0),
    Lines = lists:sublist([fit(Line, Width) || Line <- Lines1], Height),
    unicode:characters_to_binary(lists:join("\n", Lines)).

run_terminal(Backend, Width, Height) ->
    case terminal_setup() of
        {ok, SavedMode} ->
            io:put_chars("\e[?1049h\e[?25l"),
            Owner = self(),
            Reader = spawn(fun() -> input_loop(Owner) end),
            try
                case backend_call(Backend, overview, []) of
                    {ok, Data} -> loop(new(Backend, Data), Reader, Width, Height);
                    {error, Reason} -> {error, Reason}
                end
            after
                exit(Reader, kill),
                io:put_chars("\e[?25h\e[?1049l"),
                terminal_restore(SavedMode)
            end;
        {error, _Reason} -> snapshot(Backend)
    end.

loop(State, Reader, Width0, Height0) ->
    {Width, Height} = current_size(Width0, Height0),
    draw(render(State, Width, Height)),
    receive
        {tui_input, eof} -> ok;
        {tui_input, Key} ->
            case update(State, Key) of
                {quit, _State1} -> ok;
                {continue, State1} -> loop(State1, Reader, Width, Height);
                {effect, Effect, State1} ->
                    loop(perform_effect(Effect, State1), Reader, Width, Height)
            end
    after ?REFRESH_MS ->
        loop(refresh(State), Reader, Width, Height)
    end.

input_loop(Owner) ->
    case io:get_chars(standard_io, "", 1) of
        eof -> Owner ! {tui_input, eof};
        {error, _} -> Owner ! {tui_input, eof};
        Chars ->
            Owner ! {tui_input, Chars},
            input_loop(Owner)
    end.

perform_effect(refresh, State) ->
    refresh(State#{message => undefined});
perform_effect({acceptance_action, Action, ProjectId, Round}, State) ->
    Result = backend_call(maps:get(backend, State), resolve_acceptance,
        [ProjectId, Round, Action, operator_identity()]),
    refresh(State#{message => action_message(Action, Result), confirm => undefined});
perform_effect({action, Action, TaskId}, State) ->
    Backend = maps:get(backend, State),
    Actor = operator_identity(),
    Result = case Action of
        approve -> backend_call(Backend, approve, [TaskId, Actor]);
        cancel -> backend_call(Backend, cancel, [TaskId, Actor, <<"operator request from loom tui">>]);
        retry -> backend_call(Backend, resolve, [TaskId, retry, Actor]);
        abandon -> backend_call(Backend, resolve, [TaskId, abandon, Actor])
    end,
    refresh(State#{message => action_message(Action, Result), confirm => undefined}).

view_query(#{view := overview}) -> {overview, []};
view_query(#{view := {project, ProjectId}}) -> {status, [ProjectId]};
view_query(#{view := {task, TaskId}}) -> {task, [TaskId]}.

open_selected(State = #{view := overview}) ->
    case selected_item(State) of
        {task, TaskId} -> {effect, refresh, State#{view => {task, TaskId}, selection => 0, message => undefined}};
        {project, ProjectId} -> {effect, refresh, State#{view => {project, ProjectId}, selection => 0, message => undefined}};
        none -> {continue, State}
    end;
open_selected(State = #{view := {project, _ProjectId}}) ->
    case selected_item(State) of
        {task, TaskId} -> {effect, refresh, State#{view => {task, TaskId}, selection => 0, message => undefined}};
        none -> {continue, State}
    end;
open_selected(State) -> {continue, State}.

back(State = #{view := overview}) -> State;
back(State = #{view := {project, _}}) -> State#{view => overview, selection => 0, message => undefined};
back(State = #{view := {task, _}}) ->
    Task = get(maps:get(data, State), task, #{}),
    case get(Task, project_id, undefined) of
        undefined -> State#{view => overview, selection => 0, message => undefined};
        ProjectId -> State#{view => {project, ProjectId}, selection => 0, message => undefined}
    end.

request_action(State = #{view := {project, ProjectId}}, Action) ->
    Project = get(maps:get(data, State), project, #{}),
    case lists:member(Action, get(Project, available_actions, [])) of
        true ->
            Round = get(get(Project, acceptance, #{}), round, 0),
            {continue, State#{confirm => {acceptance_action, Action, ProjectId, Round}, message => undefined}};
        false -> {continue, State#{message => {error, action_not_available}}}
    end;
request_action(State = #{view := {task, TaskId}}, Action) ->
    Task = get(maps:get(data, State), task, #{}),
    Actions = get(Task, available_actions, []),
    case lists:member(Action, Actions) of
        true -> {continue, State#{confirm => {action, Action, TaskId}, message => undefined}};
        false -> {continue, State#{message => {error, action_not_available}}}
    end;
request_action(State, _Action) ->
    {continue, State#{message => {error, open_task_to_act}}}.

selected_item(State = #{view := overview, data := Data}) ->
    Attention = [case get(Item, task_id, undefined) of
        undefined -> {project, get(Item, project_id, undefined)};
        TaskId -> {task, TaskId}
    end || Item <- get(Data, attention, [])],
    Projects = [{project, get(Project, id, undefined)} || Project <- get(Data, projects, [])],
    nth(State, Attention ++ Projects);
selected_item(State = #{view := {project, _}, data := Data}) ->
    Tasks = [{task, get(Task, id, undefined)} || Task <- get(Data, tasks, [])],
    nth(State, Tasks);
selected_item(_State) -> none.

nth(State, Items) ->
    Index = maps:get(selection, State, 0),
    case length(Items) > Index of
        true -> lists:nth(Index + 1, Items);
        false -> none
    end.

selectable_count(#{view := overview, data := Data}) ->
    length(get(Data, attention, [])) + length(get(Data, projects, []));
selectable_count(#{view := {project, _}, data := Data}) -> length(get(Data, tasks, []));
selectable_count(_State) -> 0.

move_selection(State, Delta) ->
    Count = selectable_count(State),
    case Count of
        0 -> State#{selection => 0};
        _ ->
            Current = maps:get(selection, State, 0),
            State#{selection => (Current + Delta + Count) rem Count}
    end.

clamp_selection(State) ->
    Count = selectable_count(State),
    Selection = maps:get(selection, State, 0),
    State#{selection => case Count of 0 -> 0; _ -> min(Selection, Count - 1) end}.

header(State, Width) ->
    Data = maps:get(data, State, #{}),
    Capacity = get(Data, capacity, #{}),
    System = get(Data, system, #{}),
    Health = get(System, status, connected),
    Active = get(Capacity, active_count, 0),
    MaxWorkers = get(Capacity, max_workers, 0),
    Queued = get(Capacity, queued, 0),
    Title = io_lib:format(" Loom TUI | ~ts | workers ~p/~p | queued ~p ", [
        value(Health), Active, MaxWorkers, Queued
    ]),
    pad_rule(Title, Width).

view_lines(State = #{view := overview}, Width, Height) -> overview_lines(State, Width, Height);
view_lines(State = #{view := {project, _}}, Width, Height) -> project_lines(State, Width, Height);
view_lines(State = #{view := {task, _}}, Width, Height) -> task_lines(State, Width, Height).

overview_lines(State, _Width, _Height) ->
    Data = maps:get(data, State, #{}),
    Attention = get(Data, attention, []),
    Projects = get(Data, projects, []),
    Executions = [Execution || Execution <- get(Data, executions, []),
        lists:member(get(Execution, status, unknown), [queued, running])],
    Events = get(Data, events, []),
    Selection = maps:get(selection, State, 0),
    AttentionIndexed = lists:zip(lists:seq(0, length(Attention) - 1), Attention),
    AttentionVisible = case Selection < length(Attention) of
        true -> window(AttentionIndexed, Selection, 6);
        false -> lists:sublist(AttentionIndexed, 6)
    end,
    AttentionLines = indexed_section_rows("NEEDS ATTENTION", AttentionVisible, fun(Item, Index) ->
        select_prefix(State, Index) ++ io_lib:format("[~ts] ~ts / ~ts - ~ts", [
            value(get(Item, severity, warning)), value(get(Item, project_id, <<"?">>)),
            value(get(Item, title, get(Item, task_id, <<"?">>))), value(get(Item, message, <<>>))
        ])
    end),
    Offset = length(Attention),
    ProjectIndexed = lists:zip(lists:seq(Offset, Offset + length(Projects) - 1), Projects),
    ProjectVisible = case Selection >= Offset of
        true -> window(ProjectIndexed, Selection - Offset, 8);
        false -> lists:sublist(ProjectIndexed, 8)
    end,
    ProjectLines = indexed_section_rows("PROJECTS", ProjectVisible, fun(Project, Index) ->
        Counts = get(Project, state_counts, #{}),
        Active = count_states(Counts, [running, validating, reviewing]),
        select_prefix(State, Index) ++ io_lib:format("~ts  ~3B%  ~p/~p complete  ~p active  [~ts]", [
            value(get(Project, id, <<"?">>)), get(Project, progress, 0),
            get(Project, completed_count, 0), get(Project, task_count, 0), Active,
            value(get(Project, status, unknown))
        ])
    end),
    ExecutionLines = section_rows("ACTIVE EXECUTIONS", Executions, 6, fun(Execution, _Index) ->
        io_lib:format("  ~ts  ~ts  ~ts  attempt ~p  ~ts", [
            value(get(Execution, task_id, <<"?">>)), value(get(Execution, adapter, unknown)),
            location(get(Execution, location, #{})), get(Execution, attempt, 1),
            duration(get(Execution, started_at, undefined), get(Execution, duration_ms, undefined))
        ])
    end),
    EventLines = section_rows("RECENT ACTIVITY", Events, 6, fun(Event, _Index) -> event_line(Event) end),
    AttentionLines ++ ProjectLines ++ ExecutionLines ++ EventLines ++ [help_line(overview)].

project_lines(State, _Width, Height) ->
    Data = maps:get(data, State, #{}),
    Project = get(Data, project, #{}),
    Tasks = get(Data, tasks, []),
    Objective = get(get(Project, objective, #{}), objective, <<>>),
    Acceptance = get(Project, acceptance, #{}),
    Fixed = [
        io_lib:format("PROJECT ~ts  [~ts]  ~p%", [value(get(Project, id, <<"?">>)),
            value(get(Project, status, unknown)), get(Project, progress, 0)]),
        ["Objective: ", value(Objective)],
        io_lib:format("Requested by: ~ts  Autonomy: ~ts", [value(get(Project, requested_by, unknown)),
            value(get(Project, autonomy_level, unknown))]),
        io_lib:format("Objective acceptance: ~ts  Round: ~p  ~ts", [value(get(Acceptance, status, disabled)),
            get(Acceptance, round, 0), value(get(Acceptance, reason, <<>>))]),
        "",
        "TASKS"
    ],
    AvailableRows = max(3, Height - length(Fixed) - 4),
    Indexed = lists:zip(lists:seq(0, length(Tasks) - 1), Tasks),
    Visible = window(Indexed, maps:get(selection, State, 0), AvailableRows),
    TaskById = maps:from_list([{get(Task, id, undefined), Task} || Task <- Tasks]),
    TaskLines = [
        select_prefix(State, Index) ++ lists:duplicate(2 * task_depth(Task, TaskById, []), $ ) ++
        lists:flatten(io_lib:format("~ts  [~ts]  ~ts", [
            value(get(Task, id, <<"?">>)), value(get(Task, status, unknown)), reason(get(Task, waiting_reason, undefined))
        ]))
     || {Index, Task} <- Visible
    ],
    Fixed ++ TaskLines ++ ["", help_line(project)].

task_lines(State, _Width, Height) ->
    Data = maps:get(data, State, #{}),
    Task = get(Data, task, #{}),
    Executions = get(Data, executions, []),
    Latest = case Executions of [Execution | _] -> Execution; [] -> #{} end,
    Actions = get(Task, available_actions, []),
    Worker = case get(Task, worker_type, undefined) of
        undefined -> get(Latest, adapter, unknown);
        WorkerType -> WorkerType
    end,
    Base = [
        io_lib:format("TASK ~ts  [~ts]", [value(get(Task, id, <<"?">>)), value(get(Task, status, unknown))]),
        ["Title: ", value(get(Task, title, <<>>))],
        ["Reason: ", reason(get(Task, waiting_reason, undefined))],
        io_lib:format("Attempt: ~p/~p  Priority: ~ts  Worker: ~ts", [
            get(get(Task, retry_policy, #{}), attempts, 0) + 1,
            get(get(Task, retry_policy, #{}), max_attempts, 3),
            value(get(Task, priority, normal)), value(Worker)
        ]),
        io_lib:format("Branch: ~ts  Commit: ~ts", [value(get(Task, branch, <<"-">>)), value(get(Latest, commit_sha, <<"-">>))]),
        io_lib:format("Execution: ~ts  Runtime: ~ts  Location: ~ts  Duration: ~ts", [
            value(get(Latest, id, <<"-">>)), value(get(Latest, runtime, unknown)),
            location(get(Latest, location, #{})), duration(get(Latest, started_at, undefined), get(Latest, duration_ms, undefined))
        ]),
        ["Actions: ", join_values(Actions)],
        "",
        "LOG TAIL"
    ],
    OutputLines = log_lines(get(Latest, output, <<>>)),
    Available = max(2, Height - length(Base) - 4),
    Tail = take_last(OutputLines, Available),
    Base ++ case Tail of [] -> ["  (no execution output)"]; _ -> [["  ", Line] || Line <- Tail] end ++
        ["", help_line(task)].

section_rows(Title, Rows, Limit, Formatter) ->
    Display = lists:sublist(Rows, Limit),
    Body = case Display of
        [] -> ["  (none)"];
        _ -> [Formatter(Row, Index) || {Index, Row} <- lists:zip(lists:seq(0, length(Display) - 1), Display)]
    end,
    ["", Title | Body].

indexed_section_rows(Title, Rows, Formatter) ->
    Body = case Rows of
        [] -> ["  (none)"];
        _ -> [Formatter(Row, Index) || {Index, Row} <- Rows]
    end,
    ["", Title | Body].

add_message_and_confirmation(State, Lines) ->
    WithMessage = case maps:get(message, State, undefined) of
        undefined -> Lines;
        Message -> Lines ++ ["", ["Status: ", message(Message)]]
    end,
    case maps:get(confirm, State, undefined) of
        {acceptance_action, Action, ProjectId, Round} -> WithMessage ++ ["",
            io_lib:format("Confirm acceptance ~ts for ~ts round ~p? [y/N]", [value(Action), value(ProjectId), Round])];
        {action, Action, TaskId} -> WithMessage ++ ["", io_lib:format("Confirm ~ts for ~ts? [y/N]", [value(Action), value(TaskId)])];
        undefined -> WithMessage
    end.

select_prefix(State, Index) ->
    case maps:get(selection, State, 0) =:= Index of true -> "> "; false -> "  " end.

help_line(overview) -> "j/k move  enter inspect  r refresh  q quit";
help_line(project) -> "j/k move  enter inspect  t retry acceptance  x abandon  b back  r refresh  q quit";
help_line(task) -> "a approve  c cancel  t retry  x abandon  b back  r refresh  q quit".

reason(undefined) -> "";
reason(#{kind := reconciliation_required}) -> "stopped after restart; reconciliation required";
reason(#{kind := dependencies, waiting_for := Dependencies}) -> ["waiting for ", join_values(Dependencies)];
reason(#{kind := dependency_integration, waiting_for := Dependencies}) -> ["waiting for integration of ", join_values(Dependencies)];
reason(#{kind := capacity_queue}) -> "queued for capacity";
reason(#{kind := capacity_denied, reason := Why}) -> ["capacity denied: ", value(Why)];
reason(#{kind := automatic_repair}) -> "waiting for a repair plan";
reason(#{kind := repair_escalated, detail := #{reason := Why}}) -> ["repair needs operator: ", value(Why)];
reason(#{kind := retry_policy_exhausted}) -> "retry policy exhausted";
reason(#{kind := awaiting_merge_approval}) -> "awaiting merge approval";
reason(#{kind := failed, detail := Detail}) -> ["failed: ", value(Detail)];
reason(#{kind := ready}) -> "ready";
reason(Value) -> value(Value).

event_line(Event) ->
    io_lib:format("  ~ts  ~ts  ~ts", [
        timestamp(get(Event, at, undefined)), value(get(Event, type, unknown)), value(get(Event, task_id, <<"">>))
    ]).

location(Location) when is_map(Location) ->
    Node = get(Location, node, undefined),
    OsPid = get(Location, os_pid, get(Location, worker_pid, undefined)),
    case {Node, OsPid} of
        {undefined, undefined} -> <<"-">>;
        {undefined, Pid} -> value(Pid);
        {NodeValue, undefined} -> value(NodeValue);
        {NodeValue, Pid} -> iolist_to_binary([value(NodeValue), "/", value(Pid)])
    end;
location(_) -> <<"-">>.

duration(_StartedAt, DurationMs) when is_integer(DurationMs) -> format_duration(DurationMs);
duration(undefined, _DurationMs) -> <<"-">>;
duration(StartedAt, _DurationMs) when is_integer(StartedAt) ->
    format_duration(max(0, erlang:system_time(millisecond) - StartedAt));
duration(_, _) -> <<"-">>.

format_duration(Milliseconds) ->
    Seconds = Milliseconds div 1000,
    Minutes = Seconds div 60,
    Remaining = Seconds rem 60,
    iolist_to_binary(io_lib:format("~2..0B:~2..0B", [Minutes, Remaining])).

timestamp(undefined) -> <<"-">>;
timestamp(Seconds) when is_integer(Seconds), Seconds < 100000000000 ->
    {{_Y, _Month, _Day}, {Hour, Minute, Second}} = calendar:system_time_to_universal_time(Seconds, second),
    iolist_to_binary(io_lib:format("~2..0B:~2..0B:~2..0B", [Hour, Minute, Second]));
timestamp(Milliseconds) when is_integer(Milliseconds) -> timestamp(Milliseconds div 1000);
timestamp(Value) -> value(Value).

task_depth(Task, TaskById, Seen) ->
    TaskId = get(Task, id, undefined),
    case lists:member(TaskId, Seen) of
        true -> 0;
        false ->
            Dependencies = get(Task, dependencies, []),
            Depths = [1 + task_depth(DependencyTask, TaskById, [TaskId | Seen]) || Dependency <- Dependencies,
                DependencyTask <- [maps:get(Dependency, TaskById, undefined)], DependencyTask =/= undefined],
            case Depths of [] -> 0; _ -> lists:max(Depths) end
    end.

window(Items, _Selection, Limit) when length(Items) =< Limit -> Items;
window(Items, Selection, Limit) ->
    Start = max(0, min(Selection - (Limit div 2), length(Items) - Limit)),
    lists:sublist(lists:nthtail(Start, Items), Limit).

count_states(Counts, States) -> lists:sum([get(Counts, State, 0) || State <- States]).

log_lines(Output) ->
    Binary = iolist_to_binary(value(Output)),
    string:split(Binary, <<"\n">>, all).

take_last(Items, Count) when length(Items) =< Count -> Items;
take_last(Items, Count) -> lists:nthtail(length(Items) - Count, Items).

join_values([]) -> <<"none">>;
join_values(Values) -> iolist_to_binary(lists:join(", ", [value(Item) || Item <- Values])).

message({error, Reason}) -> ["error: ", value(Reason)];
message({ok, Text}) -> value(Text);
message(Value) -> value(Value).

action_message(Action, {ok, _Result}) -> {ok, iolist_to_binary([value(Action), " completed"])};
action_message(_Action, {error, Reason}) -> {error, Reason};
action_message(Action, Other) -> {ok, iolist_to_binary([value(Action), ": ", value(Other)])}.

operator_identity() ->
    unicode:characters_to_binary(os:getenv("LOOM_APPROVED_BY", os:getenv("USER", "unknown"))).

backend_call(Backend, Function, Arguments) ->
    try apply(Backend, Function, Arguments) of
        Result -> Result
    catch
        Class:Reason -> {error, {backend_failure, Class, Reason}}
    end.

terminal_size() ->
    case {io:columns(), io:rows(), os:getenv("TERM")} of
        {{ok, Width}, {ok, Height}, Term} when Term =/= false, Term =/= "dumb" -> {ok, Width, Height};
        _ -> error
    end.

current_size(Width, Height) ->
    case terminal_size() of
        {ok, NewWidth, NewHeight} -> {NewWidth, NewHeight};
        error -> {Width, Height}
    end.

terminal_setup() ->
    Saved = string:trim(os:cmd("stty -g < /dev/tty 2>/dev/null")),
    case re:run(Saved, "^[0-9A-Fa-f:;]+$", [{capture, none}]) of
        match ->
            _ = os:cmd("stty -icanon -echo min 1 time 0 < /dev/tty 2>/dev/null"),
            {ok, {dev_tty, Saved}};
        %% Some restricted PTYs expose geometry but no controlling terminal
        %% to child ports. Keep the dashboard interactive in cooked mode;
        %% keys will be delivered after Enter instead of failing closed.
        nomatch -> {ok, cooked}
    end.

terminal_restore(cooked) -> ok;
terminal_restore({dev_tty, SavedMode}) ->
    _ = os:cmd("stty " ++ SavedMode ++ " < /dev/tty 2>/dev/null"),
    ok.

draw(Content) -> io:put_chars(["\e[H\e[2J", Content]).

pad_rule(Text0, Width) ->
    Text = sanitize(Text0),
    Padding = max(0, Width - length(Text)),
    Text ++ lists:duplicate(Padding, $-).

fit(Text, Width) ->
    Clean = sanitize(Text),
    case length(Clean) =< Width of
        true -> Clean;
        false when Width > 1 -> lists:sublist(Clean, Width - 1) ++ [16#2026];
        false -> lists:sublist(Clean, Width)
    end.

sanitize(Text) ->
    Codepoints = case unicode:characters_to_list(Text) of
        List when is_list(List) -> List;
        {error, Converted, _Rest} -> Converted;
        {incomplete, Converted, _Rest} -> Converted
    end,
    [Codepoint || Codepoint <- Codepoints,
        Codepoint =:= 9 orelse Codepoint >= 32,
        Codepoint =/= 127,
        not (Codepoint >= 128 andalso Codepoint =< 159),
        Codepoint =/= 16#1B].

value(undefined) -> <<"-">>;
value(Value) when is_binary(Value) -> Value;
value(Value) when is_list(Value) -> unicode:characters_to_binary(Value);
value(Value) when is_atom(Value) -> atom_to_binary(Value);
value(Value) -> iolist_to_binary(io_lib:format("~tp", [Value])).

get(Map, Key, Default) when is_map(Map) ->
    maps:get(Key, Map, maps:get(atom_to_binary(Key), Map, Default));
get(_Value, _Key, Default) -> Default.

key([Character]) -> Character;
key(<<Character>>) -> Character;
key(Character) when is_integer(Character) -> Character;
key(_) -> undefined.
