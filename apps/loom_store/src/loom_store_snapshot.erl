%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Immutable records for offline administration. Not a configurable runtime
%% backend: no open, transaction, put, delete, sync, counter or ownership API.
-module(loom_store_snapshot).
-export([new/1,get/3,list/2,list_events/2,read_transaction/2,workflow_executions/3,
         workflow_range/5,workflow_finishes/6,capabilities/0]).
-include("loom_store.hrl").
new(Rows) when is_list(Rows),length(Rows)=<10000 ->
    M=maps:from_list([{{T,element(2,R)},R}||{T,R}<-Rows]),
    true=map_size(M)=:=length(Rows),{?MODULE,M}.
capabilities()->#{read_only=>true,durable=>false,conditional_commit=>false}.
get({?MODULE,M},T,K)->case maps:find({T,K},M) of {ok,R}->{ok,R};error->{error,not_found} end.
list({?MODULE,M},T)->lists:sort([R||{{Table,_},R}<-maps:to_list(M),Table=:=T]).
list_events(H,W)->[R||R<-list(H,events),R#event.project_id=:=W].
read_transaction(_,F)->F().
workflow_executions(H,Ids,Limit)->bound([R||R<-list(H,executions),lists:member(R#execution.project_id,Ids)],Limit).
workflow_range(H,S,From,Before,Limit)->
    bound([R||R<-list(H,projects),W<-[maps:get(workflow,R#project.planning_context)],
        maps:get(scope,maps:get(context,W))=:=S,maps:get(created_at,W)>=From,maps:get(created_at,W)<Before],Limit).
workflow_finishes(H,S,Statuses,From,Before,Limit)->
    bound([R||R<-list(H,projects),W<-[maps:get(workflow,R#project.planning_context)],
        maps:get(scope,maps:get(context,W))=:=S,lists:member(R#project.status,Statuses),
        At<-[maps:get(finished_at,W,undefined)],is_integer(At),At>=From,At<Before],Limit).
bound(R,L)->case length(R)=<L of true->{ok,R};false->{error,query_limit_exceeded} end.
