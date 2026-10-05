%% Host-configured content-addressed archive. Paths never come from API commands.
-module(loom_archive_files).
-export([put/3,get/2]).
put(Hash,Bytes,Opts)->
    case hash(Bytes)=:=Hash of
        false->{error,archive_corrupt};
        true->
            Path=path(Hash,Opts),ok=filelib:ensure_dir(Path),
            Temp=Path++".tmp-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12),lowercase)),
            case file:open(Temp,[write,binary,exclusive,raw]) of
                {ok,F}->
                    try
                        ok=file:write(F,Bytes),ok=file:sync(F),ok=file:close(F),
                        case file:make_link(Temp,Path) of
                            ok->ok;
                            {error,eexist}->case get(Hash,Opts) of {ok,Bytes}->ok;_-> {error,archive_corrupt} end;
                            Error->Error
                        end
                    after file:close(F),file:delete(Temp) end;
                Error->Error
            end
    end.
get(Hash,Opts)->
    Path=path(Hash,Opts),
    case file:read_file_info(Path) of
        {ok,Info} when element(2,Info)=<4194304 ->
            case file:read_file(Path) of
                {ok,B}->case hash(B)=:=Hash of true->{ok,B};false->{error,archive_corrupt} end;
                Error->Error
            end;
        _->{error,archive_unavailable}
    end.
path(Hash,#{directory:=Dir}) when is_binary(Hash),byte_size(Hash)=:=64 ->
    match=re:run(Hash,<<"^[a-f0-9]{64}$">>,[{capture,none}]),
    filename:join(unicode:characters_to_list(Dir),binary_to_list(Hash)).
hash(B)->binary:encode_hex(crypto:hash(sha256,B),lowercase).
