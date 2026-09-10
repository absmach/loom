%% Read-only, bounded views of committed Git objects. Never follows worktree links.
-module(loom_repository_context).
-export([open/1, overview/1, current/1, tools/0, call/3]).

-define(TREE_BYTES, 1048576).
-define(FILE_BYTES, 65536).
-define(OUTPUT_BYTES, 8192).

open(#{repo_path := Repo} = Options) ->
    try
        Path = filename:absname(to_list(Repo)),
        Ref = to_binary(maps:get(base_ref, Options, "HEAD")),
        case revision(Path, Ref) of
            {ok, Revision} ->
                case git(Path, ["ls-tree", "-r", "-z", "-l", binary_to_list(Revision)], ?TREE_BYTES) of
                    {ok, 0, Tree, false} ->
                        Entries = [entry(Line) || Line <- binary:split(Tree, <<0>>, [global]), Line =/= <<>>],
                        Files = maps:from_list([{maps:get(path, E), E} || E <- Entries, regular(E)]),
                        Snapshot = #{repo_path => Path, base_ref => Ref, baseline_revision => Revision,
                                     files => Files, excluded_entries => length(Entries) - map_size(Files)},
                        {ok, Snapshot};
                    {ok, _, _, true} -> {error, repository_index_too_large};
                    _ -> {error, repository_unavailable}
                end;
            Error -> Error
        end
    catch _:_ -> {error, invalid_repository_context} end;
open(_) -> {error, repository_required}.

current(#{repo_path := Path, base_ref := Ref, baseline_revision := Expected}) ->
    case revision(Path, Ref) of
        {ok, Expected} -> ok;
        {ok, _} -> {error, repository_changed_during_planning};
        Error -> Error
    end.

overview(Snapshot = #{files := Files, baseline_revision := Revision}) ->
    {ok, Listing} = call(Snapshot, <<"loom_list_files">>, #{<<"limit">> => 100}),
    Instructions = [case read(Snapshot, Path, 1, 100) of
        {ok, Result} -> Result;
        {error, Reason} -> #{path => Path, error => Reason}
    end || Path <- [<<"AGENTS.md">>, <<"README.md">>, <<"CONTRIBUTING.md">>], maps:is_key(Path, Files)],
    #{baseline_revision => Revision, files => maps:get(files, Listing),
      file_count => map_size(Files), files_truncated => maps:get(truncated, Listing),
      instructions => Instructions, excluded_entries => maps:get(excluded_entries, Snapshot),
      limits => #{file_bytes => ?FILE_BYTES, response_text_bytes => ?OUTPUT_BYTES,
                  search_files => 100, index_bytes => ?TREE_BYTES}}.

tools() ->
    Path = #{type => <<"string">>, maxLength => 1024},
    [spec(<<"loom_list_files">>, <<"List regular committed files at the planning baseline. Use prefix and next_cursor to narrow or page the index.">>,
          #{<<"prefix">> => Path, <<"after">> => Path, <<"limit">> => integer(1, 100)}, []),
     spec(<<"loom_read_file">>, <<"Read a committed UTF-8 file at the planning baseline. Paths are repository-relative; symlinks and untracked files are unavailable. Use next_line for continuation.">>,
          #{<<"path">> => Path#{minLength => 1}, <<"start_line">> => integer(1, 65536),
            <<"limit">> => integer(1, 200)}, [<<"path">>]),
     spec(<<"loom_search_repository">>, <<"Search literal text in up to 100 regular text files at the planning baseline. Narrow prefix when truncated. Results include revision:path:line:text.">>,
          #{<<"query">> => #{type => <<"string">>, minLength => 1, maxLength => 256},
            <<"prefix">> => Path}, [<<"query">>])].

call(Snapshot, Name, Args) when is_map(Args) ->
    case [S || S = #{name := N} <- tools(), N =:= Name] of
        [#{inputSchema := Schema}] ->
            case valid(Args, Schema) of
                true -> operation(Snapshot, Name, Args);
                false -> {error, invalid_arguments}
            end;
        [] -> {error, unknown_tool}
    end;
call(_, _, _) -> {error, invalid_arguments}.

operation(#{files := Files, baseline_revision := Revision}, <<"loom_list_files">>, Args) ->
    Prefix = maps:get(<<"prefix">>, Args, <<>>), After = maps:get(<<"after">>, Args, <<>>),
    Limit = maps:get(<<"limit">>, Args, 100),
    Paths = [P || P <- lists:sort(maps:keys(Files)), prefix(Prefix, P), P > After],
    {Page, _} = take_lines(lists:sublist(Paths, Limit), [], 0), More = length(Paths) > length(Page),
    {ok, #{baseline_revision => Revision, files => Page, truncated => More,
           next_cursor => case More of true -> lists:last(Page); false -> null end}};
operation(Snapshot, <<"loom_read_file">>, Args) ->
    read(Snapshot, maps:get(<<"path">>, Args), maps:get(<<"start_line">>, Args, 1), maps:get(<<"limit">>, Args, 200));
operation(Snapshot = #{files := Files}, <<"loom_search_repository">>, Args) ->
    Query = maps:get(<<"query">>, Args), Prefix = maps:get(<<"prefix">>, Args, <<>>),
    Candidates = [P || P <- lists:sort(maps:keys(Files)), prefix(Prefix, P)],
    Eligible = [P || P <- Candidates, maps:get(size, maps:get(P, Files)) =< ?FILE_BYTES],
    Selected = lists:sublist(Eligible, 100),
    Skipped = length(Candidates) - length(Eligible),
    case search(Snapshot, Query, Selected, length(Eligible) > length(Selected) orelse Skipped > 0) of
        {ok, Result} -> {ok, Result#{skipped_large_files => Skipped}};
        Error -> Error
    end.

read(#{files := Files, repo_path := Repo, baseline_revision := Revision}, Path, Start, Limit) ->
    case maps:find(Path, Files) of
        {ok, #{size := Size}} when Size > ?FILE_BYTES -> {error, file_too_large};
        {ok, #{oid := Oid}} ->
            case git(Repo, ["cat-file", "blob", binary_to_list(Oid)], ?FILE_BYTES) of
                {ok, 0, Content, false} ->
                    case text(Content) andalso binary:match(Content, <<0>>) =:= nomatch of
                        false -> {error, not_text_file};
                        true ->
                            Lines = binary:split(Content, <<"\n">>, [global]),
                            Remaining = lists:nthtail(min(Start - 1, length(Lines)), Lines),
                            {Page, BytesTruncated} = take_lines(lists:sublist(Remaining, Limit), [], 0),
                            More = BytesTruncated orelse length(Remaining) > length(Page),
                            case {Page, Remaining} of
                                {[], [_|_]} -> {error, line_too_large};
                                _ -> {ok, #{baseline_revision => Revision, path => Path, start_line => Start,
                                            content => iolist_to_binary(lists:join(<<"\n">>, Page)),
                                            truncated => More,
                                            next_line => case More of true -> Start + length(Page); false -> null end}}
                            end
                    end;
                _ -> {error, repository_unavailable}
            end;
        error -> {error, file_not_found}
    end.

search(#{baseline_revision := Revision}, _Query, [], More) ->
    {ok, #{baseline_revision => Revision, matches => <<>>, searched_files => 0, truncated => More}};
search(#{repo_path := Repo, baseline_revision := Revision}, Query, Paths, More) ->
    Args = ["grep", "-n", "-I", "-F", "--no-color", "--no-textconv", "-e", to_list(Query),
            binary_to_list(Revision), "--"] ++ [to_list(P) || P <- Paths],
    case git(Repo, Args, ?OUTPUT_BYTES) of
        {ok, Code, Data, Cut} when Code =:= 0; Code =:= 1; Cut ->
            Text = utf8_prefix(Data),
            {ok, #{baseline_revision => Revision, matches => Text,
                   searched_files => length(Paths), truncated => More orelse Cut orelse Text =/= Data}};
        _ -> {error, repository_unavailable}
    end.

take_lines([], Acc, _) -> {lists:reverse(Acc), false};
take_lines([Line|Rest], Acc, Bytes) when Bytes + byte_size(Line) + 1 =< ?OUTPUT_BYTES ->
    take_lines(Rest, [Line|Acc], Bytes + byte_size(Line) + 1);
take_lines(_, Acc, _) -> {lists:reverse(Acc), true}.
prefix(Prefix, Path) -> byte_size(Prefix) =< byte_size(Path) andalso
    binary:part(Path, 0, byte_size(Prefix)) =:= Prefix.
entry(Line) ->
    [Header, Path] = binary:split(Line, <<"\t">>),
    [Mode, Type, Oid, Size] = string:lexemes(Header, " "),
    #{path => Path, mode => Mode, type => Type, oid => Oid,
      size => case Size of <<"-">> -> 0; _ -> binary_to_integer(Size) end}.
regular(#{mode := Mode, type := <<"blob">>, path := Path}) ->
    (Mode =:= <<"100644">> orelse Mode =:= <<"100755">>) andalso safe_path(Path);
regular(_) -> false.
safe_path(Path) -> text(Path) andalso byte_size(Path) =< 1024 andalso
    not lists:any(fun(C) -> C < 32 orelse C =:= 127 end, binary_to_list(Path)).

spec(Name, Description, Properties, Required) ->
    #{name => Name, description => Description, inputSchema => #{type => <<"object">>,
      properties => Properties, required => Required, additionalProperties => false}}.
integer(Min, Max) -> #{type => <<"integer">>, minimum => Min, maximum => Max}.
valid(Args, #{properties := Props, required := Required}) ->
    lists:all(fun(K) -> maps:is_key(K, Args) end, Required) andalso
    lists:all(fun({K, V}) -> case maps:find(K, Props) of
        {ok, #{type := <<"integer">>, minimum := Min, maximum := Max}} -> is_integer(V) andalso V >= Min andalso V =< Max;
        {ok, #{type := <<"string">>, maxLength := Max} = S} -> is_binary(V) andalso text(V) andalso
            byte_size(V) >= maps:get(minLength, S, 0) andalso byte_size(V) =< Max andalso safe_path(V);
        _ -> false
    end end, maps:to_list(Args)).
text(B) -> is_binary(unicode:characters_to_binary(B, utf8, utf8)).
utf8_prefix(B) -> case unicode:characters_to_binary(B, utf8, utf8) of
    Valid when is_binary(Valid) -> Valid;
    {_, Valid, _} -> Valid
end.
revision(Path, Ref) ->
    case git(Path, ["rev-parse", "--verify", "--end-of-options", to_list(<<Ref/binary, "^{commit}">>)], 256) of
        {ok, 0, Output, false} -> {ok, string:trim(Output)};
        _ -> {error, invalid_repository_revision}
    end.

%% Short-lived port owner keeps late exit messages out of the context service mailbox.
git(Path, Args, MaxBytes) ->
    Parent = self(), Ref = make_ref(),
    {Pid, Monitor} = spawn_monitor(fun() ->
        Result = try
            Git = os:find_executable("git"),
            Port = open_port({spawn_executable, Git}, [in, binary, exit_status, use_stdio, stderr_to_stdout,
                {env, [{"GIT_NO_REPLACE_OBJECTS", "1"}, {"GIT_TERMINAL_PROMPT", "0"},
                       {"GIT_DIR", false}, {"GIT_COMMON_DIR", false}, {"GIT_WORK_TREE", false},
                       {"GIT_INDEX_FILE", false}, {"GIT_NAMESPACE", false},
                       {"GIT_OBJECT_DIRECTORY", false}, {"GIT_ALTERNATE_OBJECT_DIRECTORIES", false}]},
                {args, ["--no-pager", "--no-optional-locks", "--literal-pathspecs", "-C", Path,
                        "-c", "color.ui=false", "-c", "core.quotePath=false"] ++ Args}]),
            collect(Port, MaxBytes, [], 0, erlang:monotonic_time(millisecond) + 4000)
        catch _:_ -> {error, git_failed} end,
        Parent ! {Ref, Result}
    end),
    receive
        {Ref, Result} -> erlang:demonitor(Monitor, [flush]), Result;
        {'DOWN', Monitor, process, Pid, _} -> {error, git_failed}
    after 5000 -> exit(Pid, kill), erlang:demonitor(Monitor, [flush]), {error, git_timeout}
    end.
collect(Port, Max, Acc, Size, Deadline) ->
    receive
        {Port, {data, Data}} when Size + byte_size(Data) > Max ->
            try port_close(Port) catch _:_ -> ok end,
            {ok, 0, iolist_to_binary(lists:reverse([binary:part(Data, 0, Max - Size)|Acc])), true};
        {Port, {data, Data}} -> collect(Port, Max, [Data|Acc], Size + byte_size(Data), Deadline);
        {Port, {exit_status, Code}} -> {ok, Code, iolist_to_binary(lists:reverse(Acc)), false}
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
        try port_close(Port) catch _:_ -> ok end, {error, git_timeout}
    end.
to_binary(V) -> unicode:characters_to_binary(V).
to_list(V) when is_binary(V) -> unicode:characters_to_list(V);
to_list(V) when is_list(V) -> V.
