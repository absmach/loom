# Separate service process for S7 qualification only. Never use this permissive
# policy or fixture credential file for a production service.
"1" = System.fetch_env!("LOOM_S7_QUALIFICATION")
Code.require_file(System.fetch_env!("ATOMIC_LOOM_CATALOGUE"))

defmodule AtomicShadowHostPolicy do
  def authorize(_, _, _, _), do: :allow
  def execute(_, _), do: raise("remote operation executed in service")
end

config = %{
  host: "127.0.0.1", port: String.to_integer(System.fetch_env!("LOOM_S7_PGPORT")),
  database: "loom_s7", username: "postgres", password: "postgres", tls: :local
}
{:ok, _} = Loom.Postgres.migrate(config)
workflows = Map.merge(Atomic.Orchestration.Loom.Catalogue.workflows(), Atomic.Orchestration.Loom.Catalogue.live_workflows())
operations = for name <- Atomic.Orchestration.Loom.Catalogue.operation_names(), version <- ["1", "2"], into: %{} do
  {{name, version}, %{module: AtomicShadowHostPolicy, options: %{}, dispatch: :remote,
    effect: :billable, reserve_microunits: 10}}
end
{:ok, _} = Loom.Server.Host.start_link(
  pool_name: :atomic_shadow_pool, postgres: config,
  instance: [id: "atomic-shadow-qualification", name: AtomicShadowInstance,
    budget_microunits: 1_000_000, operations: operations,
    remote: %{recovery: :reattach, max_outstanding: 64},
    authorization: %{module: AtomicShadowHostPolicy, options: %{}}],
  server: [http: [ip: {127, 0, 0, 1}, port: String.to_integer(System.fetch_env!("LOOM_S7_PORT"))],
    workflows: workflows,
    authenticate: Loom.Server.Credentials.resolver(System.fetch_env!("LOOM_S7_CREDENTIALS"))])
File.write!(System.fetch_env!("LOOM_S7_READY"), "ready")
Process.sleep(:infinity)
