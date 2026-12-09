%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Frozen schema-9 dashboard identities at exporter pin adaa9f7c77dd732fc5bd2808b8b987811c61882c.
%% These are data atoms only. No host module is loaded and no callback is invoked.
%% A custom deployment needs a reviewed vocabulary extension, never archive-driven
%% binary_to_atom or module loading. Separate host migration/authority checks still apply.
-module(loom_pg_legacy_vocabulary).
-export([atoms/0]).
atoms()->legacy_runtime_atoms()++['Elixir.DashboardHost.Operation','Elixir.DashboardHost.Policy','Elixir.DashboardHost.RemoteOperation','Elixir.DashboardHost.RepairOperation'].
%% Literal atom delta from the six removed Erlang modules at runtime pin
%% 75e30560f143f8fb9947a4a4ea5e4ba64604200f, against current trusted sources.
%% Includes old record/receipt keys and symbols formerly interned when those
%% modules loaded. These are fixed data, never callable archive-selected code.
legacy_runtime_atoms()->['$1','$2','$_','$end_of_table',
                         '$loom_host_outbox_schema','=:=','_',acceptance,
                         acceptance_criteria,allocated,allocated_id,
                         already_exists,atomic,attributes,autonomy_level,
                         backup,backup_failed,backup_path,badmatch,
                         base_commit,branch,changed_files,
                         check_existing_indexes,check_workflow_index,
                         commit_sha,const,convert,cost,create_schema,
                         create_table,defaults,description,directory,disabled,
                         disc_copies,empty_source,ensure_counters_table,
                         ensure_receipts,ensure_schema,ensure_scoped_tables,
                         ensure_version,ensure_writable,exit_status,
                         expected_files,external_size,import_error,
                         import_too_large,import_transaction_failed,
                         imported_at_unix_ms,incompatible_receipt_store,
                         incompatible_source_table,incompatible_table,
                         incomplete_execution_index,incomplete_finish_index,
                         incomplete_source,incomplete_target,
                         incomplete_workflow_index,
                         inconsistent_completed_workflow,
                         inconsistent_execution_status,index,index_read,
                         invalid_event_id,invalid_execution,invalid_source,
                         invalid_source_counter,invalid_task,
                         invalid_task_status,invalid_workflow_metadata,
                         invalid_workflow_status,is_running,is_transaction,
                         legacy_attributes,list_to_atom,local_sync_log,
                         location,lock,log_ref,loom_effects_mnesia,
                         loom_engine_cost_ledger,loom_engine_events,
                         loom_engine_executions,loom_engine_notifications,
                         loom_engine_projects,loom_engine_tasks,
                         loom_host_delivery,loom_host_effect,loom_host_outbox,
                         loom_import,loom_import_receipt,loom_import_receipts,
                         loom_mnesia_counters,loom_outbox_mnesia,
                         loom_scoped_counter,loom_scoped_counters,
                         loom_scoped_record,loom_scoped_records,
                         loom_scoped_schema,loom_scoped_schemas,
                         loom_standalone_import_v1,loom_store_import,
                         loom_store_legacy,loom_store_mnesia,match_object,
                         migrate_capacity_controls,migrate_execution_index,
                         migrate_finish_index,migrate_scoped,
                         migrate_workflow_index,mnesia,mnesia_not_running,
                         mnesia_schema,mnesia_start,mnesia_table,model,
                         namespace,nanosecond,next_counter,normalized,
                         objective_document,open_table,orphan_activity,
                         orphan_execution,orphan_record,orphan_task,
                         pending_retry_schedule,physical,prefix,preview,
                         read_lock,read_snapshot,receipt_layout,
                         receipt_store_unavailable,record_info,record_name,
                         reference,repair_history,repair_instructions,
                         review_history,round,runtime,safe_legacy,
                         schema_backup_failed,schema_changed,
                         schema_migration_failed,scoped_store_initialization,
                         scoped_table,select,source_changed,
                         source_unavailable,specs,storage_type,
                         store_unavailable,sync_log,sync_transaction,
                         table_info,tables,target_tx,target_unavailable,
                         timed_out,token_usage,unknown_table,
                         unsupported_cost_ledger,unsupported_product_record,
                         unsupported_schema_version,unsupported_source_record,
                         unsupported_source_table,unsupported_target_schema,
                         valid_scoped_record,valid_scoped_table,
                         validation_history,wait_for_tables,wild_pattern,
                         worktree,write_lock_table,yes].
