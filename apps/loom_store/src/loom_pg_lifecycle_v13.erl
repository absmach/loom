%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Backfill only the already encoded scope; never decode host operation payloads.
-module(loom_pg_lifecycle_v13).
-export([migrate/1]).
migrate(P)->page(P,first).
page(P,After)->
    {Where,Args}=case After of first->{"",[]};{AfterI,AfterW}->{" WHERE (instance_id,workflow_id)>($1,$2)",[AfterI,AfterW]} end,
    {ok,_,Rows}=loom_pg_connection:query(P,["SELECT instance_id,workflow_id,scope FROM loom.workflows",Where," ORDER BY instance_id,workflow_id LIMIT 128"],Args),
    lists:foreach(fun({I,W,Scope})->
        Account=case Scope of
            null->null;
            _->case loom_pg_records:decode(Scope) of
                #{application:=A,tenant:=T}->loom_pg_records:encode(#{application=>A,tenant=>T});
                _->null end
        end,
        {ok,1}=loom_pg_connection:query(P,"UPDATE loom.workflows SET account_scope=$3 WHERE instance_id=$1 AND workflow_id=$2",[I,W,Account])
    end,Rows),
    case Rows of []->ok;_->{LastI,LastW,_}=lists:last(Rows),page(P,{LastI,LastW}) end.
