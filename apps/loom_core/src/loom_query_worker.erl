%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% SQL collection queries use a short-lived heap so large retained cohorts cannot
%% stay resident in a LiveView. Caller death and the deadline cancel the borrower.
-module(loom_query_worker).
-export([call/1]).
call(Fun) ->
    Caller=self(), Token=make_ref(),
    Words=256*1024*1024 div erlang:system_info(wordsize),
    {Worker,Monitor}=spawn_opt(fun()->
        Reply=try {value,Fun()} catch C:R:S->{raised,C,R,S} end,
        Caller!{Token,Reply}
    end,[monitor,{max_heap_size,#{size=>Words,kill=>true,error_logger=>false}}]),
    spawn(fun()->watch(Caller,Worker) end),
    receive
        {Token,{value,Value}}->demonitor(Monitor,[flush]),Value;
        {Token,{raised,C,R,S}}->demonitor(Monitor,[flush]),erlang:raise(C,R,S);
        {'DOWN',Monitor,process,Worker,_}->loom_workflow:error_result(unavailable)
    after 10000 ->
        exit(Worker,kill),
        receive {'DOWN',Monitor,process,Worker,_}->ok end,
        receive {Token,_}->ok after 0->ok end,
        loom_workflow:error_result(unavailable)
    end.
watch(Caller,Worker) ->
    C=monitor(process,Caller),W=monitor(process,Worker),
    receive
        {'DOWN',C,process,Caller,_}->exit(Worker,kill);
        {'DOWN',W,process,Worker,_}->ok
    after 10000->exit(Worker,kill)
    end.
