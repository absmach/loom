%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Waitpoint tokens: a journaled step creates an unguessable token for one of its
%% signal names and hands its URL to an external system or a person. Completing
%% the token delivers that signal to the step, as the run's own context, without
%% any Loom credential: possession of the token is the authority, so treat it as
%% a secret. A token completes its signal at most once.
-module(loom_waitpoint).
-include_lib("loom_store/include/loom_store.hrl").
-export([create/3, complete/3]).

%% Inside the journal begin transaction: record the token for this step.
create(Store, Envelope, SignalName) ->
    #{workflow_id := W, task_id := T} = Envelope,
    {ok, #task{title = Step}} = loom_store:get(Store, tasks, T),
    Token = <<"wp_", (base64:encode(crypto:strong_rand_bytes(24), #{mode => urlsafe, padding => false}))/binary>>,
    ok = loom_store:put(Store, capacity_controls, #capacity_control{id = {waitpoint, Token},
        data = #{version => 1, workflow_id => W, step_id => Step, signal_name => SignalName}}),
    Token.

%% Deliver `Value` as the token's signal, whatever revision the run is at.
%% Completing it again with the same value answers as the first time.
complete(Instance, Token, Value) when is_binary(Token), byte_size(Token) =< 128 ->
    loom_api:command(fun() ->
        Options = loom_instance:options(Instance),
        Store = loom_services:store(Options),
        case loom_store:get(Store, capacity_controls, {waitpoint, Token}) of
            {ok, #capacity_control{data = #{workflow_id := W, step_id := Step, signal_name := Name}}} ->
                deliver(Options, Store, W, Step, Name, Token, Value);
            _ -> loom_workflow:error_result(waitpoint_not_found)
        end
    end);
complete(_, _, _) -> loom_workflow:error_result(waitpoint_not_found).

deliver(Options, Store, W, Step, Name, Token, Value) ->
    case loom_store:get(Store, projects, W) of
        {ok, P} ->
            Meta = loom_workflow:metadata(P),
            Command = #{schema_version => 1, workflow_id => W, step_id => Step, signal_name => Name, value => Value,
                command_id => <<"wp-", (binary:encode_hex(crypto:hash(sha256, Token), lowercase))/binary>>},
            {loom_service, Registry, _} = maps:get(job_sup, Options),
            loom_control:deliver(signal, Registry, Options, maps:get(context, Meta), Command);
        _ -> loom_workflow:error_result(waitpoint_not_found)
    end.
