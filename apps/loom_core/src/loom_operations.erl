%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% The operations an instance can run: those its host configured at start, and
%% those deployed since (ADR 0014). The host's always win, so a deployment can
%% never replace code the host trusts.
%%
%% Deployed entries live in a table of the instance, one row for each operation,
%% and go with it. What makes them durable is the deployment itself.
-module(loom_operations).
-export([new/0, all/1, find/2, find/3, put/2, remove/2, deployed/1]).

new() -> ets:new(loom_operations, [public, set, {read_concurrency, true}]).

%% Every operation, by {Name, Version}.
all(Options) ->
    Host = host(Options),
    case deployed(Options) of
        Deployed when map_size(Deployed) =:= 0 -> Host;
        Deployed -> maps:merge(Deployed, Host)
    end.

find(Key, Options) ->
    case {host(Options), Options} of
        {#{Key := Entry}, _} -> {ok, Entry};
        {_, #{deployed_operations := Table}} ->
            case ets:lookup(Table, Key) of [{_, Entry}] -> {ok, Entry}; [] -> error end;
        _ -> error
    end.
find(Key, Options, Default) ->
    case find(Key, Options) of {ok, Entry} -> Entry; error -> Default end.

%% Add or replace entries, all at once: no reader sees a part of them.
put(#{deployed_operations := Table}, Entries) ->
    true = ets:insert(Table, maps:to_list(Entries)), ok.
remove(#{deployed_operations := Table}, Keys) ->
    lists:foreach(fun(Key) -> ets:delete(Table, Key) end, Keys).

%% The table also holds the deployed versions (loom_deployment), under other keys.
deployed(#{deployed_operations := Table}) ->
    maps:from_list(ets:select(Table, [{{{'$1', '$2'}, '$3'}, [], [{{{{'$1', '$2'}}, '$3'}}]}]));
deployed(_) -> #{}.

host(Options) -> maps:get(operations, Options, #{}).
