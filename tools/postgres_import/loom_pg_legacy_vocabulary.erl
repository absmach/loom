%% Frozen schema-9 dashboard identities at exporter pin adaa9f7c77dd732fc5bd2808b8b987811c61882c.
%% These are data atoms only. No host module is loaded and no callback is invoked.
%% A custom deployment needs a reviewed vocabulary extension, never archive-driven
%% binary_to_atom or module loading. Host migration/authority checks remain pending.
-module(loom_pg_legacy_vocabulary).
-export([atoms/0]).
atoms()->['Elixir.DashboardHost.Operation','Elixir.DashboardHost.Policy','Elixir.DashboardHost.RemoteOperation','Elixir.DashboardHost.RepairOperation'].
