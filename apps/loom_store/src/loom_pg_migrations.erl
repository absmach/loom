%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Explicit administration only. Runtime check/1 never creates or alters objects.
-module(loom_pg_migrations).
-export([migrate/1, migrate/2, check/1, grant_runtime/2, manifest/0]).

manifest() ->
    [begin
        Path = filename:join([code:priv_dir(loom_store),"postgres",Name]),
        {ok,Sql} = file:read_file(Path),
        #{version => Version, checksum => binary:encode_hex(crypto:hash(sha256,Sql),lowercase), sql => Sql}
    end || {Version,Name} <- [{1,"0001_foundation.sql"},{2,"0002_store.sql"},{3,"0003_engine_events.sql"},{4,"0004_recovery_index.sql"},{5,"0005_accounting.sql"},{6,"0006_pending_work.sql"},{7,"0007_collections.sql"},{8,"0008_receiver_identity.sql"},{9,"0009_query_projections.sql"},{10,"0010_remote_workers.sql"},{11,"0011_execution_primitives.sql"},{12,"0012_runtime_pools.sql"},{13,"0013_storage_lifecycle.sql"},{14,"0014_service_lifecycle.sql"},{15,"0015_timezone_schedules.sql"},{16,"0016_journal_entries.sql"},{17,"0017_stream_entries.sql"},{18,"0018_memory_entries.sql"},{19,"0019_discovery_flags.sql"},{20,"0020_attempt_builds.sql"},{21,"0021_notification_due.sql"}]].

migrate(Config) -> migrate(Config,length(manifest())).

%% Administrative forward-only target; older targets cannot downgrade a database.
migrate(Config,Target) when is_integer(Target),Target>0,Target=<21 ->
    connected(Config, fun(P) ->
        try
            ok = command(P,"BEGIN"),
            {ok,_,_} = loom_pg_connection:query(P,"SELECT pg_advisory_xact_lock(74219931001)",[]),
            ok = command(P,"CREATE SCHEMA IF NOT EXISTS loom"),
            ok = command(P,"CREATE TABLE IF NOT EXISTS loom.schema_migrations "
                "(version integer PRIMARY KEY, checksum text NOT NULL, catalog_checksum text NOT NULL, applied_at timestamptz NOT NULL DEFAULT now())"),
            Files = lists:sublist(manifest(),Target),
            {ok,_,Rows} = loom_pg_connection:query(P,"SELECT version,checksum FROM loom.schema_migrations ORDER BY version",[]),
            true = compatible(Rows,Files),
            true = (Rows =:= [] orelse catalog_matches(P)),
            lists:foreach(fun(#{version := V,checksum := Hash,sql := Sql}) ->
                case lists:keymember(V,1,Rows) of
                    true -> ok;
                    false ->
                        Raw = epgsql:squery(P,Sql),
                        Results = case is_list(Raw) of true -> Raw; false -> [Raw] end,
                        true = lists:all(fun(R) -> case R of {ok,_,_} -> true; {ok,_Updated} -> true; _ -> false end end,Results),
                        case V of
                            5 -> ok = loom_pg_accounting_v5:migrate(P);
                            6 -> ok = loom_pg_pending_v6:migrate(P);
                            10 -> ok = loom_pg_remote_v10:migrate(P);
                            13 -> ok = loom_pg_lifecycle_v13:migrate(P);
                            18 -> ok = loom_pg_memory_v18:migrate(P);
                            19 -> ok = loom_pg_discovery_v19:migrate(P);
                            20 -> ok = loom_pg_builds_v20:migrate(P);
                            _ -> ok
                        end,
                        {ok,1} = loom_pg_connection:query(P,"INSERT INTO loom.schema_migrations(version,checksum,catalog_checksum) VALUES ($1,$2,$3)",[V,Hash,catalog_hash(P)])
                end
            end,Files),
            ok = command(P,"COMMIT"), {ok,#{schema_version => length(Files)}}
        catch _:_ -> rollback(P), {error,migration_failed} end
    end);
migrate(_,_) -> {error,invalid_migration_target}.

check(Config) -> connected(Config, fun(P) ->
    try
        ok = command(P,"BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY"),
        check_connection(P)
    catch _:_ -> {error,schema_unavailable}
    after rollback(P) end
end).

check_connection(P) ->
    case loom_pg_connection:query(P,"SELECT version,checksum FROM loom.schema_migrations ORDER BY version",[]) of
        {ok,_,Rows} ->
            Files = manifest(),
            case compatible(Rows,Files) andalso length(Rows) =:= length(Files) andalso catalog_matches(P) of
                true -> {ok,#{schema_version => length(Files)}};
                false -> {error,incompatible_schema}
            end;
        _ -> {error,schema_unavailable}
    end.

%% Role is trusted host configuration; fixed identifier grammar prevents SQL injection.
grant_runtime(Config,Role) when is_binary(Role) ->
    case re:run(Role,<<"^[a-z][a-z0-9_]{0,62}$">>,[{capture,none}]) of
        match -> connected(Config,fun(P) ->
            Quoted = ["\"",Role,"\""],
            try
                ok = command(P,"BEGIN"),
                ok = command(P,["GRANT USAGE ON SCHEMA loom TO ",Quoted]),
                ok = command(P,["GRANT USAGE ON ALL SEQUENCES IN SCHEMA loom TO ",Quoted]),
                ok = command(P,["GRANT SELECT,INSERT,UPDATE,DELETE ON ALL TABLES IN SCHEMA loom TO ",Quoted]),
                ok = command(P,["REVOKE INSERT,UPDATE,DELETE ON loom.schema_migrations,loom.import_receipts,loom.import_chunks FROM ",Quoted]),
                %% Owners may advance their fence, but activation is admin-only.
                ok = command(P,["REVOKE UPDATE,DELETE ON loom.instances FROM ",Quoted]),
                ok = command(P,["GRANT UPDATE(owner_epoch,owner_backend_pid) ON loom.instances TO ",Quoted]),
                ok = command(P,"COMMIT"), ok
            catch _:_ -> rollback(P), {error,grant_failed} end
        end);
        nomatch -> {error,invalid_role}
    end;
grant_runtime(_,_) -> {error,invalid_role}.

compatible(Rows,Files) ->
    Expected = [{maps:get(version,F),maps:get(checksum,F)} || F <- Files],
    Rows =:= lists:sublist(Expected,length(Rows)).
command(P,Sql) -> case loom_pg_connection:query(P,Sql,[]) of {ok,_,_} -> ok; _ -> error(command_failed) end.
connected(C,Fun) ->
    case loom_pg_connection:open(C) of
        {ok,P} -> try Fun(P) after epgsql:close(P) end;
        Error -> Error
    end.

rollback(P) -> _ = loom_pg_connection:query(P,"ROLLBACK",[]), ok.

%% Fingerprint structural definitions, excluding OIDs, owners, grants and data.
%% This catches missing/altered columns, defaults, keys, constraints and indexes.
catalog_matches(P) ->
    try
        {ok,_,[{Expected}]} = loom_pg_connection:query(P,
            "SELECT catalog_checksum FROM loom.schema_migrations ORDER BY version DESC LIMIT 1",[]),
        Expected =:= catalog_hash(P)
    catch _:_ -> false end.
catalog_hash(P) ->
    Queries = [
        "SELECT c.relname,c.relkind::text,c.relpersistence::text,c.relrowsecurity,c.relforcerowsecurity "
        "FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='loom'",
        "SELECT c.relname,a.attname,a.attnum,format_type(a.atttypid,a.atttypmod),a.attnotnull,"
        "pg_get_expr(d.adbin,d.adrelid) FROM pg_attribute a JOIN pg_class c ON c.oid=a.attrelid "
        "JOIN pg_namespace n ON n.oid=c.relnamespace LEFT JOIN pg_attrdef d ON d.adrelid=a.attrelid AND d.adnum=a.attnum "
        "WHERE n.nspname='loom' AND a.attnum>0 AND NOT a.attisdropped",
        "SELECT c.relname,k.conname,pg_get_constraintdef(k.oid),k.convalidated FROM pg_constraint k "
        "JOIN pg_class c ON c.oid=k.conrelid JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='loom'",
        "SELECT c.relname,pg_get_indexdef(i.indexrelid),i.indisvalid,i.indisready FROM pg_index i "
        "JOIN pg_class c ON c.oid=i.indrelid JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='loom'"],
    Data = [begin {ok,_,Rows}=loom_pg_connection:query(P,Q,[]),lists:sort(Rows) end || Q <- Queries],
    binary:encode_hex(crypto:hash(sha256,term_to_binary(Data)),lowercase).
