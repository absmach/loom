%% Local execution runtime backed by open_port/2. It captures combined
%% stdout/stderr and returns structured process metadata for validation,
%% workers, and review adapters.
-module(loom_runtime_local).

-behaviour(loom_runtime_backend).

-export([run/3, os_process_alive/1]).

-define(DEFAULT_TIMEOUT_MS, infinity).

%% The guard's cleanup() reaps its whole descendant tree before it exits on
%% every path (normal, timeout, output limit, control-pipe EOF from caller
%% death), so the guard's own OS pid disappearing is sufficient proof its
%% descendants are already gone. Linux-only, like the guard itself.
os_process_alive(Pid) when is_integer(Pid) ->
    filelib:is_dir("/proc/" ++ integer_to_list(Pid)).

run(Command, Args, Options) when is_list(Args), is_map(Options) ->
    case os:find_executable(to_list(Command)) of
        false ->
            {error, #{reason => executable_not_found, command => to_list(Command)}};
        Executable ->
            run_executable(Executable, [to_list(Arg) || Arg <- Args], Options)
    end.

run_executable(Executable, Args, Options) ->
    Limit = maps:get(max_output_bytes, Options, 1048576),
    Timeout = maps:get(timeout_ms, Options, ?DEFAULT_TIMEOUT_MS),
    case valid_limits(Limit, Timeout) of
        false -> {error, #{reason => invalid_runtime_limits}};
        true ->
            Helper = filename:join(code:priv_dir(loom_runtime), "loom_process_guard"),
            case filelib:is_regular(Helper) of
                false -> {error, #{reason => process_guard_unavailable}};
                true -> run_guard(Helper, Executable, Args, Options, Limit, Timeout)
            end
    end.

valid_limits(Limit, Timeout) ->
    is_integer(Limit) andalso Limit > 0 andalso Limit =< 16777216 andalso
        (Timeout =:= infinity orelse
            (is_integer(Timeout) andalso Timeout > 0 andalso Timeout =< 2147483647)).

run_guard(Helper, Executable, Args, Options, Limit, Timeout) ->
    StartedMono = erlang:monotonic_time(millisecond),
    Base = #{execution_id => maps:get(execution_id, Options,
                integer_to_binary(erlang:unique_integer([positive, monotonic]))),
        started_at => erlang:system_time(millisecond), node => node(),
        os_pid => undefined, timed_out => false, output_bytes => 0,
        output_truncated => false, max_output_bytes => Limit},
    TimeoutArg = case Timeout of infinity -> "0"; _ -> integer_to_list(Timeout) end,
    GuardArgs = [TimeoutArg, integer_to_list(Limit), Executable | Args],
    %% Install the shutdown handler before launching to cover startup races.
    WasTrapping = process_flag(trap_exit, true),
    try open_port({spawn_executable, Helper}, port_options(GuardArgs, Options)) of
        Port ->
            %% Report the guard's OS pid before running: an untrappable kill of
            %% this process still lets a caller-side reconciler poll for the
            %% guard's own cleanup() to finish before trusting resources are free.
            notify_guard_pid(Port, Options),
            %% An ordinary supervisor shutdown waits for OS cleanup before the
            %% worker exits and its capacity lease is released. Untrappable kill
            %% still closes the control pipe, triggering independent cleanup.
            try collect(Port, StartedMono, Base, maps:get(log_fun, Options, undefined), [], WasTrapping)
            after close_port(Port) end
    catch
        error:Reason -> {error, Base#{reason => {process_guard_start_failed, Reason}}}
    after
        process_flag(trap_exit, WasTrapping)
    end.

port_options(Args, Options) ->
    %% The helper owns bidirectional control; the command itself receives EOF.
    Base = [binary, {packet, 4}, exit_status, use_stdio, {args, Args}],
    WithCwd =
        case maps:get(cwd, Options, undefined) of
            undefined -> Base;
            Cwd -> [{cd, to_list(Cwd)} | Base]
        end,
    Env0 = normalize_env(maps:get(env, Options, #{})),
    %% Some coding CLIs use PWD to select their workspace before consulting cwd.
    %% Do not let the Loom server's inherited PWD select a different repository.
    Env = case maps:get(cwd, Options, undefined) of
        undefined -> Env0;
        Directory -> [{"PWD", filename:absname(to_list(Directory))} | proplists:delete("PWD", Env0)]
    end,
    [{env, Env} | WithCwd].

normalize_env(Env) when is_map(Env) ->
    maps:fold(fun(K, V, Acc) -> [{to_list(K), to_list(V)} | Acc] end, [], Env);
normalize_env(Env) when is_list(Env) ->
    [{to_list(K), to_list(V)} || {K, V} <- Env].

collect(Port, StartedMono, Base, LogFun, Acc, WasTrapping) ->
    receive
        {Port, {data, <<"P", Pid/binary>>}} ->
            collect(Port, StartedMono, Base#{os_pid => binary_to_integer(Pid)}, LogFun, Acc, WasTrapping);
        {Port, {data, <<"D", Data/binary>>}} ->
            emit_log(LogFun, Data),
            %% One chunk in flight bounds the port mailbox as well as the result.
            %% The helper may already have closed after a limit or timeout;
            %% its final frame is still queued ahead of exit_status.
            try port_command(Port, <<"A">>) catch error:badarg -> ok end,
            collect(Port, StartedMono,
                Base#{output_bytes => maps:get(output_bytes, Base) + byte_size(Data)},
                LogFun, [Data | Acc], WasTrapping);
        {Port, {data, <<"X", Status/binary>>}} ->
            finish(Status, StartedMono, Base, Acc);
        {Port, {exit_status, Status}} ->
            {error, (result(StartedMono, Base, Acc))#{
                reason => process_guard_failed, guard_exit_status => Status,
                exit_status => undefined}};
        {'EXIT', _Sender, Reason} when WasTrapping =:= false, Reason =/= normal ->
            try port_command(Port, <<"C">>) catch error:badarg -> ok end,
            await_cleanup(Port),
            exit(Reason);
        {'EXIT', _Sender, normal} when WasTrapping =:= false ->
            collect(Port, StartedMono, Base, LogFun, Acc, WasTrapping)
    end.

await_cleanup(Port) ->
    receive
        {Port, {data, <<"X", _/binary>>}} -> ok;
        {Port, {data, _}} -> await_cleanup(Port);
        {Port, {exit_status, _}} -> ok
    end.

finish(<<"exit:", Code/binary>>, StartedMono, Base, Acc) ->
    Status = binary_to_integer(Code),
    Result = (result(StartedMono, Base, Acc))#{exit_status => Status},
    case Status of
        0 -> {ok, Result};
        _ -> {error, Result#{reason => nonzero_exit}}
    end;
finish(Status, StartedMono, Base, Acc) ->
    Reason = case Status of
        <<"timeout">> -> timeout;
        <<"output_limit">> -> output_limit;
        _ -> process_guard_failed
    end,
    {error, (result(StartedMono, Base, Acc))#{reason => Reason,
        exit_status => Reason, timed_out => Reason =:= timeout,
        output_truncated => Reason =:= output_limit}}.

notify_guard_pid(_Port, #{guard_pid_fun := Fun}) when not is_function(Fun, 1) -> ok;
notify_guard_pid(Port, #{guard_pid_fun := Fun}) ->
    case erlang:port_info(Port, os_pid) of
        {os_pid, Pid} -> try Fun(Pid) catch _:_ -> ok end;
        undefined -> ok
    end,
    ok;
notify_guard_pid(_Port, _Options) -> ok.

emit_log(undefined, _Data) -> ok;
emit_log(LogFun, Data) when is_function(LogFun, 1) ->
    try LogFun(Data) catch _:_ -> ok end,
    ok.

close_port(Port) ->
    try port_close(Port) catch error:badarg -> ok end.

result(StartedMono, Base, Acc) ->
    Output = iolist_to_binary(lists:reverse(Acc)),
    Base#{output => safe_text(Output), finished_at => erlang:system_time(millisecond),
        duration_ms => erlang:monotonic_time(millisecond) - StartedMono}.

%% CLI output is not necessarily valid UTF-8, especially at an output boundary.
%% Preserve valid text, replacing malformed/incomplete bytes for all consumers.
safe_text(Binary) ->
    case unicode:characters_to_list(Binary) of
        Text when is_list(Text) -> Text;
        {error, Prefix, <<_, Rest/binary>>} -> Prefix ++ [16#fffd | safe_text(Rest)];
        {incomplete, Prefix, _} -> Prefix ++ [16#fffd]
    end.

to_list(Value) when is_binary(Value) -> unicode:characters_to_list(Value);
to_list(Value) when is_atom(Value) -> atom_to_list(Value);
to_list(Value) when is_list(Value) -> Value.
