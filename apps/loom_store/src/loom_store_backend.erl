%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_store_backend).

-callback init() -> ok.
-callback put(Table :: atom(), Record :: tuple()) -> ok.
-callback get(Table :: atom(), Key :: term()) -> {ok, tuple()} | {error, not_found}.
-callback list(Table :: atom()) -> [tuple()].
-callback delete(Table :: atom(), Key :: term()) -> ok.
-callback append_event(Event :: tuple()) -> ok.
-callback list_events(ProjectId :: term()) -> [tuple()].
-callback next_id(Prefix :: atom() | binary() | string()) -> binary().
-callback next_event_id() -> integer().
-callback capabilities() -> map().
-callback transaction(term(), fun(() -> term())) -> term().

-callback read_transaction(term(), fun(() -> term())) -> term().

%% Full instance-scoped contract. Legacy callbacks above remain during migration.
-callback put(term(), atom(), tuple()) -> ok.
-callback get(term(), atom(), term()) -> {ok, tuple()} | {error, not_found}.
-callback list(term(), atom()) -> [tuple()].
-callback delete(term(), atom(), term()) -> ok.
-callback append_event(term(), tuple()) -> ok.
-callback list_events(term(), term()) -> [tuple()].
-callback next_id(term(), atom() | binary() | string()) -> binary().
-callback next_event_id(term()) -> non_neg_integer().
-callback workflow_range(term(), map(), non_neg_integer(), non_neg_integer(), pos_integer()) -> term().
-callback workflow_executions(term(), [binary()], pos_integer()) -> term().
-callback workflow_finishes(term(), map(), [atom()], non_neg_integer(), non_neg_integer(), pos_integer()) -> term().
