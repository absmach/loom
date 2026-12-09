%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Compare the real native read projections over two immutable offline snapshots.
-module(loom_pg_views).
-include_lib("loom_store/include/loom_store.hrl").
-export([compare/4]).
compare(Source,Target,Instances,A)->
    S=views(Source,Instances,A),T=views(Target,Instances,A),
    loom_pg_stage:need(S=:=T,public_view_mismatch),
    #{public_view_sha256=>loom_pg_stage:hash(term_to_binary(S,[deterministic])),public_views=>length(S)}.
views(Rows,Instances,A)->lists:append([instance(Rows,I,A)||I<-Instances]).
instance(Rows,I,A)->
    O=loom_pg_host:options(I,Rows,A),H=maps:get(store,O),
    %% Preserve the real host policy identity used by continuation compatibility.
    Native=O#{authorization:=#{module=>'Elixir.DashboardHost.Policy',options=>#{}}},
    Pid=loom_pg_snapshot:instance(O),
    try
        Projects=loom_pg_snapshot:list(H,projects),
        Workflow=[begin
            W=loom_workflow:metadata(P),Context=maps:get(context,W),
            S=loom_workflow:snapshot(P,Native),
            %% Only elapsed duration depends on the instant of a read. Durable
            %% terminal durations, timestamps and all eligibility fields compare.
            Stable=case P#project.status of active->maps:remove(duration_ms,S);cancelling->maps:remove(duration_ms,S);_->S end,
            {I,workflow,P#project.id,Stable,events(Pid,Context,P#project.id,0,[]),
                maps:get(commands,W),loom_store:budget_totals(H,P#project.id)}
        end||P<-Projects],
        Attempts=[begin
            Evidence=(loom_workflow:attempt_evidence(E))#{measurements=>loom_measurements:projection(H,E#execution.id),
                attempt_report=>loom_attempt_reports:projection(H,E#execution.id)},
            {I,attempt,E#execution.id,Evidence,activity(H,E#execution.id,0,[]),artifact(E,Evidence,Rows,I)}
        end||E<-loom_pg_snapshot:list(H,executions)],
        Contexts=lists:usort([maps:get(context,loom_workflow:metadata(P))||P<-Projects]),
        {ok,#capacity_control{data=Setting}}=loom_store:get(H,capacity_controls,local_workers),
        Controls=[{I,controls,C,checked(loom_capacity_control:query(O,C,Setting)),
            checked(loom_budget_control:query(O,C)),checked(loom_outstanding_control:query(O,C)),loom_store:held_count(H)}||C<-Contexts],
        Schedules=[begin C=maps:get(context,D),Q=#{schema_version=>1,schedule_id=>Id},
            {I,schedule,Scope,Id,checked(loom_query:schedule(Pid,C,Q)),
                history(Pid,C,Id,0,[])}
        end||#workflow_schedule{id={Scope,Id},data=D}<-loom_pg_snapshot:list(H,workflow_schedules)],
        Workflow++Attempts++Controls++Schedules
    after loom_pg_snapshot:close(Pid) end.
checked({ok,V})->V;
checked(_)->throw({stage,public_view_unavailable}).
events(P,C,W,After,Acc)->
    V=checked(loom_query:events(P,C,#{schema_version=>1,workflow_id=>W,after_sequence=>After,limit=>100})),
    New=Acc++maps:get(events,V),
    case maps:get(has_more,V) of false->New;true->events(P,C,W,maps:get(next_cursor,V),New) end.
activity(H,E,After,Acc)->
    V=loom_activity:page(H,E,#{after_sequence=>After,limit=>100}),
    New=Acc++maps:get(entries,V),
    case maps:get(has_more,V) of false->New;true->activity(H,E,maps:get(next_cursor,V),New) end.
history(P,C,Id,After,Acc)->
    V=checked(loom_query:schedule_history(P,C,#{schema_version=>1,schedule_id=>Id,after_sequence=>After,limit=>100})),
    New=Acc++maps:get(occurrences,V),
    case maps:get(has_more,V) of false->New;true->history(P,C,Id,maps:get(next_cursor,V),New) end.
artifact(E,V,Rows,I)->
    case maps:get(output_available,V) andalso not maps:get(output_omitted,V,false) of
        false->unavailable;
        true->[#task{title=Step}]=[T||{J,tasks,T}<-Rows,J=:=I,T#task.id=:=E#execution.task_id],
            Report=#{workflow_id=>E#execution.project_id,step_id=>Step,attempt_id=>E#execution.id,
                schema_version=>1,operation=>maps:get(operation,V),status=>maps:get(status,V),output=>maps:get(output,V)},
            B=iolist_to_binary(json:encode(Report,fun json_value/2)),{byte_size(B),loom_pg_stage:hash(B)}
    end.
json_value(V,F) when is_map(V)->
    json:encode_key_value_list(lists:sort([{case K of A when is_atom(A)->atom_to_binary(A);_->K end,Item}||{K,Item}<-maps:to_list(V)]),F);
json_value(V,F)->json:encode_value(V,F).
