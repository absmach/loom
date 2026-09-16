%% Intake transitions are serialized by loom_planner. Public views omit runtime options.
-module(loom_intake).
-include("loom_code_store.hrl").
-export([create/5, answer/4, pause/3, prepare/2, complete/2, fail/2, cancel/2,
         get/1, list/0, view/1, question/1, valid_text/2]).

create(Objective, Mode, Question, Evidence, Options) ->
    case length(loom_code_store:list(intakes)) < maps:get(max_intakes, Options, 100) of
        false -> {error, intake_limit_reached};
        true ->
            Now = erlang:system_time(second),
            I = #intake{id = loom_code_store:next_id(<<"intake">>), objective = Objective,
                mode = Mode, options = Options, owner = self(), question = Question,
                planning_context = Evidence, created_at = Now, updated_at = Now},
            saved_view(I)
    end.

get(Id) ->
    case loom_code_store:get(intakes, Id) of
        {ok, I} -> {ok, view(I)};
        _ -> {error, intake_not_found}
    end.
list() ->
    [view(I) || I <- lists:sort(fun(A, B) -> A#intake.id < B#intake.id end, loom_code_store:list(intakes))].

answer(Id, Round, Answer, Actor) ->
    case is_integer(Round) andalso Round > 0 andalso valid_text(Answer, 4096) andalso valid_text(Actor, 256) of
        false -> {error, invalid_intake_answer};
        true ->
            case loom_code_store:get(intakes, Id) of
                {ok, I} -> accept_answer(I, Round, Answer, Actor);
                _ -> {error, intake_not_found}
            end
    end.

accept_answer(I, Round, Answer, Actor) ->
    case [A || A = #{round := R} <- I#intake.answers, R =:= Round] of
        [#{answer := Answer, answered_by := Actor}] -> {ok, view(I)};
        [_] -> {error, intake_answer_conflict};
        [] when I#intake.status =/= awaiting_clarification -> {error, intake_not_waiting};
        [] when I#intake.round =/= Round -> {error, stale_intake_round};
        [] ->
            case owned(I) of
                false -> {error, intake_owned_by_other_planner};
                true ->
                    Entry = (I#intake.question)#{round => Round, answer => Answer, answered_by => Actor,
                        answered_at => erlang:system_time(second),
                        baseline_revision => maps:get(baseline_revision, I#intake.planning_context, null)},
                    Updated = I#intake{status = planning, owner = self(), answers = I#intake.answers ++ [Entry]},
                    save(Updated), {resume, Updated}
            end
    end.

pause(I, Question, Evidence) ->
    Limit = maps:get(max_clarification_rounds, I#intake.options, 3),
    Next = case I#intake.round < Limit of
        true -> I#intake{status = awaiting_clarification, round = I#intake.round + 1,
                         question = Question, planning_context = Evidence};
        false -> I#intake{status = escalated, question = Question, planning_context = Evidence,
                          error = <<"Clarification round limit reached; revise and resubmit the objective">>}
    end,
    saved_view(Next).

prepare(I, #{project := Project, tasks := Tasks}) ->
    %% Retain the candidate ID before project startup can have side effects.
    Next = I#intake{project_id = Project#project.id, task_count = length(Tasks)},
    save(Next), Next.

complete(I, #{project := Project, tasks := Tasks}) ->
    Status = case I#intake.mode of start -> submitted; preview -> planned end,
    Next = I#intake{status = Status, project_id = Project#project.id, task_count = length(Tasks),
                    planning_context = Project#project.planning_context, question = #{}},
    saved_view(Next).

fail(I, Reason) ->
    %% Retain the error category, not arbitrary adapter output or runtime options.
    Code = case Reason of
        R when is_atom(R) -> R;
        {R, _} when is_atom(R) -> R;
        _ -> planning_failed
    end,
    Next = I#intake{status = failed, error = atom_to_binary(Code)},
    saved_view(Next).

cancel(Id, Actor) ->
    case {valid_text(Actor, 256), loom_code_store:get(intakes, Id)} of
        {true, {ok, I = #intake{status = cancelled}}} -> {ok, view(I)};
        {true, {ok, I = #intake{status = Status}}} when Status =:= awaiting_clarification; Status =:= escalated ->
            case owned(I) of
                true ->
                    Next = I#intake{status = cancelled, error = <<"Cancelled by ", Actor/binary>>},
                    saved_view(Next);
                false -> {error, intake_owned_by_other_planner}
            end;
        {true, {ok, _}} -> {error, intake_not_cancellable};
        {true, _} -> {error, intake_not_found};
        _ -> {error, invalid_actor}
    end.

owned(#intake{owner = Owner}) -> Owner =:= self() orelse not is_process_alive(Owner).
save(I) -> loom_code_store:put(intakes, I#intake{updated_at = erlang:system_time(second)}).
saved_view(I) -> save(I), ?MODULE:get(I#intake.id).

view(I) ->
    Status = case I#intake.status =:= planning andalso not is_process_alive(I#intake.owner) of
        true -> interrupted;
        false -> I#intake.status
    end,
    #{intake_id => I#intake.id, status => Status, round => I#intake.round,
      question => I#intake.question, answers => I#intake.answers,
      objective => loom_objective:to_map(I#intake.objective),
      planning_context => I#intake.planning_context, project_id => nullable(I#intake.project_id),
      task_count => I#intake.task_count, error => nullable(I#intake.error),
      created_at => I#intake.created_at, updated_at => I#intake.updated_at}.

question(Graph) when is_map(Graph) ->
    case field(Graph, clarification, absent) of
        absent -> none;
        Request when is_map(Request) ->
            Q = field(Request, question, undefined), Reason = field(Request, reason, undefined),
            case map_size(Request) =:= 2 andalso valid_text(Q, 2048) andalso valid_text(Reason, 2048)
                 andalso field(Graph, tasks, missing) =:= [] of
                true -> {ok, #{question => Q, reason => Reason}};
                false -> {error, invalid_intake_clarification}
            end;
        _ -> {error, invalid_intake_clarification}
    end;
question(_) -> {error, invalid_planner_response}.

field(Map, Key, Default) -> maps:get(Key, Map, maps:get(atom_to_binary(Key), Map, Default)).

valid_text(B, Max) when is_binary(B), byte_size(B) > 0, byte_size(B) =< Max ->
    is_binary(unicode:characters_to_binary(B, utf8, utf8)) andalso string:trim(B) =/= <<>>;
valid_text(_, _) -> false.
nullable(undefined) -> null;
nullable(V) -> V.
