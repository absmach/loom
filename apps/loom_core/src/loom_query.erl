%% Native Events and Query API. Reads recheck current host authority.
-module(loom_query).
-include_lib("loom_store/include/loom_store.hrl").
-export([get/3, attempt/3, activity/3, events/3, list/3]).

get(Instance, Context, Query) ->
    with_workflow(workflow_get, Instance, Context, Query, fun(Project, Options) ->
        bounded(loom_workflow:snapshot(Project, Options))
    end).
attempt(Instance, Context, Query) ->
    with_attempt(attempt_get, Instance, Context, Query, fun(E, _) ->
        bounded(loom_workflow:attempt_evidence(E))
    end).
activity(Instance, Context, Query) ->
    with_attempt(activity_query, Instance, Context, Query, fun(E, Options) ->
        bounded((loom_activity:page(loom_services:store(Options), E#execution.id, Query))#{
            workflow_id => E#execution.project_id, step_id => maps:get(step_id, Query),
            capture_enabled => maps:get(activity, Options, undefined) =/= undefined})
    end).
with_attempt(Type, Instance, Context, Query, Fun) ->
    with_workflow(Type, Instance, Context, Query, fun(Project, Options) ->
        W = loom_workflow:metadata(Project),
        TaskId = maps:get(maps:get(step_id, Query), maps:get(task_ids, W), undefined),
        case loom_store:get(loom_services:store(Options), executions, maps:get(attempt_id, Query)) of
            {ok, E = #execution{project_id = ProjectId, task_id = TaskId}} when ProjectId =:= Project#project.id ->
                Fun(E, Options);
            _ -> loom_workflow:error_result(not_found)
        end
    end).
events(Instance, Context, Query) ->
    with_workflow(query, Instance, Context, Query, fun(Project, Options) ->
        W = loom_workflow:metadata(Project), After = maps:get(after_sequence, Query), Limit = maps:get(limit, Query),
        case loom_event_history:check_cursor(W, Project#project.id, After) of
            ok -> event_page(Project, Options, W, After, Limit);
            Error -> Error
        end
    end).
event_page(Project, Options, W, After, Limit) ->
    Events = [#{schema_version => 1, instance_id => maps:get(instance_id, W),
        scope => maps:get(scope, maps:get(context, W)), workflow_id => Project#project.id,
        sequence => Revision, workflow_revision => Revision, type => atom_to_binary(E#event.type),
        at_unix_ms => E#event.at, data => Data}
        || E = #event{payload = #{workflow_revision := Revision, data := Data}} <-
            loom_store:list_events(loom_services:store(Options), Project#project.id), Revision > After],
    Page = lists:sublist(lists:sort(fun(A, B) -> maps:get(sequence, A) < maps:get(sequence, B) end, Events), Limit),
    Cursor = case Page of [] -> After; _ -> maps:get(sequence, lists:last(Page)) end,
    bounded(#{schema_version => 1, events => Page, next_cursor => Cursor, has_more => length(Events) > Limit,
        event_history => loom_event_history:projection(W)}).
list(Instance, Context, Query) ->
    case loom_workflow:boundary(workflow_list, Context, Query) of
        ok ->
            Options = loom_instance:options(Instance),
            case loom_authorization:check(Options, list, Context, Query) of
                ok ->
                    Projects = lists:keysort(#project.id, loom_store:list(loom_services:store(Options), projects)),
                    Visible = [P || P <- Projects, P#project.id > maps:get(after_id, Query),
                        {ok, P} =:= loom_workflow:lookup(Options, Context, P#project.id),
                        ok =:= loom_authorization:check(Options, read, Context, #{workflow_id => P#project.id}),
                        matches(loom_workflow:summary(P), Query)],
                    Page = lists:sublist(Visible, maps:get(limit, Query)),
                    Cursor = case Page of [] -> maps:get(after_id, Query); _ -> (lists:last(Page))#project.id end,
                    bounded(#{schema_version => 1, workflows => [loom_workflow:summary(P) || P <- Page],
                        next_cursor => Cursor, has_more => length(Visible) > length(Page)});
                Error -> Error
            end;
        Error -> Error
    end.

with_workflow(Type, Instance, Context, Query, Fun) ->
    case loom_workflow:boundary(Type, Context, Query) of
        ok ->
            Options = loom_instance:options(Instance),
            case loom_workflow:lookup(Options, Context, maps:get(workflow_id, Query)) of
                {ok, Project} ->
                    case loom_authorization:check(Options, read, Context, #{workflow_id => Project#project.id}) of
                        ok ->
                            %% Authorization is a host callback and stays outside
                            %% retryable transactions. Read a coherent projection
                            %% from fresh records after it grants access.
                            loom_store:transaction(loom_services:store(Options), fun() ->
                                case loom_workflow:lookup(Options, Context, Project#project.id) of
                                    {ok, Current} -> Fun(Current, Options);
                                    Error -> Error
                                end
                            end);
                        Error -> Error
                    end;
                Error -> Error
            end;
        Error -> Error
    end.
bounded(Value) ->
    case iolist_size(json:encode(Value)) =< 1048576 of
        true -> {ok, Value};
        false -> loom_workflow:error_result(output_limit_exceeded)
    end.

%% Filter authorized summaries before slicing a page; a filtered page must not
%% silently omit matches that happen to follow unfiltered records.
matches(Summary, Query) ->
    Status = maps:get(status, Query, maps:get(status, Summary)),
    Search = string:casefold(maps:get(search, Query, <<>>)),
    Text = string:casefold(iolist_to_binary(lists:join(<<" ">>,
        [maps:get(name, Summary), maps:get(host_run_id, Summary), maps:get(workflow_id, Summary)]))),
    Status =:= maps:get(status, Summary) andalso (Search =:= <<>> orelse binary:match(Text, Search) =/= nomatch).
