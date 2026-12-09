%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Immutable host-declared lineage, committed with the child's submission.
%% Children execute independently; these links imply no join/cancel/cost rollup.
-module(loom_child_runs).
-include_lib("loom_store/include/loom_store.hrl").
-export([authorize/3, submission_writes/2, page/3, resolve/3, parent/3]).
-define(LIMIT, 64).

authorize(Options, Context, Project) ->
    case reference(Project) of
        undefined -> ok;
        #{workflow_id := Id} ->
            case loom_workflow:lookup(Options, Context, Id) of
                {ok, _} ->
                    case loom_authorization:check(Options, read, Context, #{workflow_id => Id}) of
                        ok ->
                            loom_store:read_transaction(loom_services:store(Options), fun() ->
                                case checked(Options, Project) of {ok, _, _} -> ok; Error -> Error end
                            end);
                        Error -> Error
                    end;
                Error -> Error
            end
    end.

%% Database-only recheck inside workflow_submitted's transaction. No link can be
%% published without the child project, nor overwritten by activity/span writes.
submission_writes(Options, Project) ->
    case reference(Project) of
        undefined -> [];
        _ ->
            case checked(Options, Project) of
                {ok, Id, H} ->
                    Rows = maps:get(child_runs, H, []),
                    Row = #{workflow_id => Project#project.id, ordinal => length(Rows) + 1},
                    [{activity, #activity{id = Id, data = H#{child_runs => Rows ++ [Row]}}}];
                {error, #{code := Code}} -> error({invalid_child_parent, Code})
            end
    end.

reference(P) -> maps:get(parent_run, maps:get(submission, loom_workflow:metadata(P)), undefined).

checked(Options, Child) ->
    Ref = reference(Child), #{workflow_id := Id, step_id := Step, attempt_id := Attempt} = Ref,
    Context = maps:get(context, loom_workflow:metadata(Child)), Store = loom_services:store(Options),
    case {Id =/= Child#project.id, loom_workflow:lookup(Options, Context, Id),
          loom_store:get(Store, executions, Attempt)} of
        {true, {ok, P = #project{status = active}}, {ok, #execution{project_id = Id, task_id = Task, status = running}}} ->
            W = loom_workflow:metadata(P), H = history(Store, Attempt),
            Span = maps:get(span_id, Ref, null),
            ValidSpan = Span =:= null orelse lists:any(fun(#{report := S}) ->
                maps:get(<<"span_id">>, S) =:= Span end, maps:get(spans, H, [])),
            case {maps:get(Step, maps:get(task_ids, W), undefined) =:= Task,
                  ValidSpan, length(maps:get(child_runs, H, [])) < ?LIMIT} of
                {true, true, true} -> {ok, Attempt, H};
                {true, true, false} -> loom_workflow:error_result(child_run_limit_reached);
                _ -> loom_workflow:error_result(invalid_parent_run)
            end;
        _ -> loom_workflow:error_result(invalid_parent_run)
    end.

history(Store, Id) ->
    case loom_store:get(Store, activity, Id) of
        {ok, #activity{data = H}} -> H;
        {error, not_found} -> #{entries => [], next_sequence => 1}
    end.

page(Store, Attempt, Query) ->
    Rows = maps:get(child_runs, history(Store, Attempt), []),
    After = maps:get(after_sequence, Query), Limit = maps:get(limit, Query),
    Remaining = [R || R <- Rows, maps:get(ordinal, R) > After],
    Page = lists:sublist(Remaining, Limit),
    #{schema_version => 1, attempt_id => Attempt, child_runs => Page,
        total_child_runs => length(Rows), retained_limit => ?LIMIT,
        next_cursor => case Page of [] -> After; _ -> maps:get(ordinal, lists:last(Page)) end,
        has_more => length(Remaining) > Limit, cursor_ahead => After > length(Rows),
        coverage => declared_only}.

%% Policy callbacks stay outside retryable/read transactions. Each target gets
%% fresh scope/read checks; withheld targets expose only the retained ordinal.
resolve(Options, Context, Page) ->
    Page#{child_runs => [case visible(Options, Context, maps:get(workflow_id, R)) of
        {ok, P} ->
            Ref = reference(P),
            (summary(P))#{ordinal => maps:get(ordinal, R), availability => available,
                parent_span_id => maps:get(span_id, Ref, null)};
        _ -> #{ordinal => maps:get(ordinal, R), availability => unavailable}
    end || R <- maps:get(child_runs, Page)]}.

parent(Options, Context, Id) ->
    case loom_workflow:lookup(Options, Context, Id) of
        {ok, P} ->
            case reference(P) of
                undefined -> null;
                #{workflow_id := Parent} = Ref ->
                    case visible(Options, Context, Parent) of
                        {ok, ParentProject} ->
                            %% Retention may leave the child but remove its exact attempt.
                            Store = loom_services:store(Options),
                            Task = maps:get(maps:get(step_id, Ref), maps:get(task_ids,
                                loom_workflow:metadata(ParentProject)), undefined),
                            case loom_store:get(Store, executions, maps:get(attempt_id, Ref)) of
                                {ok, #execution{project_id = Parent, task_id = Task}} ->
                                    maps:merge(summary(ParentProject), Ref#{availability => available});
                                _ -> #{availability => unavailable}
                            end;
                        _ -> #{availability => unavailable}
                    end
            end;
        _ -> #{availability => unavailable}
    end.

visible(Options, Context, Id) ->
    case loom_workflow:lookup(Options, Context, Id) of
        {ok, _} ->
            case loom_authorization:check(Options, read, Context, #{workflow_id => Id}) of
                ok -> loom_store:read_transaction(loom_services:store(Options), fun() ->
                    loom_workflow:lookup(Options, Context, Id) end);
                Error -> Error
            end;
        Error -> Error
    end.
summary(P) -> maps:with([workflow_id, name, status, created_at_unix_ms, duration_ms], loom_workflow:summary(P)).
