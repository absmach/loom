%% Local execution runtime backed by open_port/2. It captures combined
%% stdout/stderr and returns structured process metadata for validation,
%% workers, and review adapters.
-module(loom_runtime_local).

-behaviour(loom_runtime_backend).

-export([run/3]).

-define(DEFAULT_TIMEOUT_MS, infinity).

run(Command, Args, Options) when is_list(Args), is_map(Options) ->
    case os:find_executable(to_list(Command)) of
        false ->
            {error, #{reason => executable_not_found, command => to_list(Command)}};
        Executable ->
            run_executable(Executable, [to_list(Arg) || Arg <- Args], Options)
    end.

run_executable(Executable, Args, Options) ->
    StartedMono = erlang:monotonic_time(millisecond),
    StartedAt = erlang:system_time(millisecond),
    ExecutionId = maps:get(
        execution_id,
        Options,
        integer_to_binary(erlang:unique_integer([positive, monotonic]))
    ),
    PortOptions = port_options(Args, Options),
    Port = open_port({spawn_executable, Executable}, PortOptions),
    OsPid = case erlang:port_info(Port, os_pid) of
        {os_pid, Pid} -> Pid;
        undefined -> undefined
    end,
    TimeoutMs = maps:get(timeout_ms, Options, ?DEFAULT_TIMEOUT_MS),
    Timer = start_timer(TimeoutMs, Port),
    LogFun = maps:get(log_fun, Options, undefined),
    collect(Port, Timer, StartedMono, StartedAt, ExecutionId, OsPid, LogFun, []).

port_options(Args, Options) ->
    %% These are one-shot commands whose input is supplied in argv/environment.
    %% An output-only port gives the child EOF on stdin. Bidirectional stdio
    %% leaves CLIs that read piped prompts waiting until the runtime timeout.
    Base = [in, binary, exit_status, stderr_to_stdout, use_stdio, {args, Args}],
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

start_timer(infinity, _Port) ->
    undefined;
start_timer(TimeoutMs, Port) when is_integer(TimeoutMs), TimeoutMs > 0 ->
    erlang:send_after(TimeoutMs, self(), {runtime_timeout, Port}).

collect(Port, Timer, StartedMono, StartedAt, ExecutionId, OsPid, LogFun, Acc) ->
    receive
        {Port, {data, Data}} ->
            emit_log(LogFun, Data),
            collect(Port, Timer, StartedMono, StartedAt, ExecutionId, OsPid, LogFun, [Acc, Data]);
        {Port, {exit_status, Status}} ->
            cancel_timer(Timer),
            Result = result(Status, StartedMono, StartedAt, ExecutionId, OsPid, Acc),
            case Status of
                0 -> {ok, Result};
                _ -> {error, Result#{reason => nonzero_exit}}
            end;
        {runtime_timeout, Port} ->
            catch port_close(Port),
            {error, (result(timeout, StartedMono, StartedAt, ExecutionId, OsPid, Acc))#{
                reason => timeout,
                timed_out => true
            }}
    end.

emit_log(undefined, _Data) ->
    ok;
emit_log(LogFun, Data) when is_function(LogFun, 1) ->
    _ = catch LogFun(Data),
    ok.

cancel_timer(undefined) ->
    ok;
cancel_timer(Timer) ->
    _ = erlang:cancel_timer(Timer),
    ok.

result(ExitStatus, StartedMono, StartedAt, ExecutionId, OsPid, Acc) ->
    FinishedMono = erlang:monotonic_time(millisecond),
    FinishedAt = erlang:system_time(millisecond),
    #{
        execution_id => ExecutionId,
        exit_status => ExitStatus,
        output => unicode:characters_to_list(iolist_to_binary(Acc)),
        started_at => StartedAt,
        finished_at => FinishedAt,
        duration_ms => FinishedMono - StartedMono,
        node => node(),
        os_pid => OsPid,
        timed_out => false
    }.

to_list(Value) when is_binary(Value) ->
    unicode:characters_to_list(Value);
to_list(Value) when is_atom(Value) ->
    atom_to_list(Value);
to_list(Value) when is_list(Value) ->
    Value.
