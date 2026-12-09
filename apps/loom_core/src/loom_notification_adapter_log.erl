%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_notification_adapter_log).
-behaviour(loom_notification_adapter).
-export([notify/2, format/1]).
notify(Notification, _) -> logger:notice("~ts", [format(Notification)]), ok.
format(Notification) -> iolist_to_binary(io_lib:format("Workflow ~ts: ~p", [
    maps:get(project_id, Notification), maps:get(type, Notification)])).
