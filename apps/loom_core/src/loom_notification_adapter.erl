%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_notification_adapter).

-callback notify(map(), map()) -> ok | {ok, map()} | {error, term()}.
