%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Message-with-start (Temporal's signal-with-start, on the run inbox): send a
%% message to the active run started under a caller's `key`, or start that run and
%% queue the message for it, in one call. A chat or ticket ID keeps one live
%% session; the next message after it finishes starts a new one.
%%
%% The key's runs are generations: generation N is submitted with a command ID
%% derived from the scope, key and N, so concurrent callers that find no active run
%% submit the same run, and the idempotent submission (or its conflict) leads every
%% caller to it. The key's index names the latest generation; a finished run moves
%% the key to the next one. The message goes through the inbox with the caller's
%% `message_id`, so a retried call never queues it twice.
-module(loom_message_start).
-include_lib("loom_store/include/loom_store.hrl").
-export([send/3]).

%% `submission` is a submission without `command_id`, validated by the submit.
send(Instance, Context, #{submission := Submission} = Command) when is_map(Submission) ->
    case loom_workflow:boundary(message_with_start, Context, maps:without([submission], Command)) of
        ok -> loom_api:command(fun() -> attempt(Instance, Context, Command, 3) end);
        Error -> Error
    end;
send(_, _, _) -> loom_workflow:error_result(invalid_request).

attempt(_, _, _, 0) -> loom_workflow:error_result(unavailable);
attempt(Instance, Context, #{key := Key, submission := Submission} = Command, Tries) ->
    Options = loom_instance:options(Instance), Store = loom_services:store(Options),
    Scope = maps:get(scope, Context),
    #{generation := Generation, workflow_id := Current} = index(Store, Scope, Key),
    case active(Store, Current) of
        true ->
            case message(Instance, Context, Current, Command) of
                {error, #{code := workflow_not_active}} -> attempt(Instance, Context, Command, Tries - 1);
                Reply -> reply(Reply, Current, Generation, false)
            end;
        false ->
            Next = Generation + 1,
            CommandId = command_id(Options, Scope, Key, Next),
            Run = loom_workflow:id(maps:get(instance_id, Options), Scope, CommandId),
            Started = case loom_control:submit(Instance, Context, Submission#{command_id => CommandId}) of
                {ok, #{workflow_id := Run}} -> {ok, true};
                %% Another caller submitted this generation with different content.
                {error, #{code := idempotency_conflict}} -> {ok, false};
                Error -> Error
            end,
            case Started of
                {ok, New} ->
                    advance(Store, Scope, Key, Next, Run),
                    case message(Instance, Context, Run, Command) of
                        %% The new run already finished: the key moves on.
                        {error, #{code := workflow_not_active}} -> attempt(Instance, Context, Command, Tries - 1);
                        Reply -> reply(Reply, Run, Next, New)
                    end;
                Error2 -> Error2
            end
    end.

message(Instance, Context, Run, #{message_id := Id, value := Value}) ->
    loom_inbox:send(Instance, Context, #{schema_version => 1, workflow_id => Run, message_id => Id, value => Value}).

reply({ok, #{sequence := Seq}}, Run, Generation, Started) ->
    {ok, #{schema_version => 1, workflow_id => Run, generation => Generation, started => Started, sequence => Seq}};
reply(Error, _, _, _) -> Error.

active(_, null) -> false;
active(Store, Run) ->
    case loom_store:get(Store, projects, Run) of
        {ok, P} -> not loom_workflow:terminal(P#project.status);
        _ -> false
    end.

command_id(Options, Scope, Key, Generation) ->
    <<"mws-", (binary:encode_hex(crypto:hash(sha256, term_to_binary(
        {maps:get(instance_id, Options), Scope, Key, Generation}, [deterministic])), lowercase))/binary>>.

index(Store, Scope, Key) ->
    case loom_store:get(Store, capacity_controls, {message_start, Scope, Key}) of
        {ok, #capacity_control{data = #{version := 1} = D}} -> D;
        _ -> #{version => 1, generation => 0, workflow_id => null}
    end.

%% Never move the key back to an older generation.
advance(Store, Scope, Key, Generation, Run) ->
    loom_store:transaction(Store, fun() ->
        case index(Store, Scope, Key) of
            #{generation := G} when G >= Generation -> ok;
            _ -> ok = loom_store:put(Store, capacity_controls, #capacity_control{id = {message_start, Scope, Key},
                data = #{version => 1, generation => Generation, workflow_id => Run}})
        end
    end).
