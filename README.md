<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/img/loom-logo-dark.svg">
  <img src="docs/img/loom-logo-light.svg" alt="Loom" width="300">
</picture>

### Durable workflows for agents, services and people

**Made with ❤ by [Abstract Machines](https://absmach.eu/)**

[![CI](https://github.com/absmach/loom/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/absmach/loom/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/absmach/loom?sort=semver)](https://github.com/absmach/loom/releases)
[![License](https://img.shields.io/badge/license-Apache%20v2.0-blue.svg)](LICENSE)

🚀 [Quick Start](#-quick-start)&ensp;•&ensp;📚 [Documentation](docs/README.md)&ensp;•&ensp;📦 [Releases](https://github.com/absmach/loom/releases)&ensp;•&ensp;🤝 [Contributing](CONTRIBUTING.md)

</div>

## 🚀 Quick Start

You need Docker Engine with Compose v2, Python 3 and OpenSSL. No Elixir toolchain or
model account is needed.

```bash
git clone https://github.com/absmach/loom.git
cd loom
python3 scripts/compose.py up
```

The script prints a token. Open **http://localhost:4117**, sign in with it and start the
`sample` workflow. The HTTP API and the MCP endpoint for agents share the same port.
[Getting started](docs/getting-started.md) covers state, credentials, upgrades and
shutdown; [Run Loom for your workflows](docs/durable-server.md) takes it from there.

## 🌍 Introduction

Loom is a durable workflow engine and service, built on Erlang/OTP and PostgreSQL, for
applications that coordinate AI agents, services and human decisions.

Agent work is long-running, costly and full of side effects: a model call that is
billed, a branch that is pushed, a payment that is sent. When a process crashes halfway,
"just retry" is not an answer. Loom records every step, attempt and effect, so a run
resumes where it stopped, an uncertain effect is resolved with evidence instead of being
replayed blindly, and a person can approve, pause, rewind or cancel at any point.

Your application keeps authentication, business data, prompts and the choice of agents
and providers. Loom keeps workflow state, scheduling, approvals and the evidence of what
happened.

**What it is:**

- A durable execution engine for multi-step, long-running workflows
- A shared service with workers in Python, JavaScript/TypeScript and Go, or an engine
  embedded in an Elixir application
- A control plane where people and agents author, deploy, run and inspect workflows

**What it is not:**

- Not an agent framework or a model provider: bring your own
- Not a black-box SaaS: it runs on your infrastructure, with your PostgreSQL
- Not a queue with retries: unknown outcomes are never silently repeated

## ✨ Key Benefits

- **Runs survive anything.** Crashes, restarts, deploys and database outages do not lose
  work. Completed steps are never repeated; a run continues where it stopped.
- **Side effects stay honest.** An effect with an unknown outcome is inspected and
  resolved with evidence, never replayed on a guess.
- **Humans stay in charge.** Approval gates, budgets and operator controls are part of
  the model, not an afterthought.
- **Built for agents to use.** Agents discover operations, write, validate, test and
  deploy workflows, and diagnose runs over MCP or the CLI.
- **No lock-in.** Plain JSON workflows, an open HTTP API and standard-library SDKs.

## 🧩 Features

### ⚙️ Workflow execution

- Dependencies, parallel branches, bounded loops, named signals and child workflows
- Journaled code: steps, sleeps, timers, waits for events and a per-run inbox
- Approval gates, pause, resume, rewind and cancellation
- Automatic retry with exponential backoff for safe-to-repeat failures
- Versioned definitions: runs finish on the version they started with

### 🖥️ Durable server

- Runs a folder of JSON workflows on PostgreSQL, with no host code to write
- Live deployment from files, the API or an agent over MCP, without a restart
- Named users with viewer, member and operator roles; every action is attributed
- Ships as a Docker image, a release, or `mix loom.serve --durable`

### 🔌 SDKs and integrations

- Worker SDKs for [Python](packages/loom_python/README.md),
  [JavaScript/TypeScript](packages/loom_js/README.md) and [Go](packages/loom_go/README.md),
  with test kits and replay checking
- [Elixir SDK](packages/loom_elixir/README.md) for embedding the engine
- Adapters for the Vercel AI SDK and the OpenAI Agents SDK, with journaled model, tool
  and MCP calls
- Push endpoints for HTTP and serverless functions, and React hooks for live runs
- Payload encryption (AES-256-GCM) and offloading of large payloads to your storage

### 🕒 Scheduling and flow control

- Cron rules with IANA timezones and DST policy, intervals and one-off runs
- Flow control: concurrency keys, throttling, debounce, priority and worker placement
- Event triggers, event batching and inbound signed webhooks
- Budgets and execution accounting with reservations and settled usage

### 📊 Operations and observability

- [Dashboard](docs/dashboard.md) (Phoenix LiveView) for runs, evidence, approvals and
  settings, with a built-in illustrated handbook
- OpenTelemetry tracing; alerts to Slack, PagerDuty, webhooks and email
- Verified archives, retention, controlled restore, drain and credential rotation
- Opt-in coordinator failover with PostgreSQL ownership fencing

## 🏗️ Architecture

| Component | Responsibility |
| --- | --- |
| [`apps/loom_core`](apps/loom_core) | Workflow execution, authorization, scheduling and queries (Erlang) |
| [`apps/loom_store`](apps/loom_store) | PostgreSQL state, transactions and ownership; ETS fixtures for tests |
| [`apps/loom_trace`](apps/loom_trace) | Optional OpenTelemetry propagation and spans |
| [Elixir SDK](packages/loom_elixir/README.md) | Public facades, builders, behaviours and host helpers |
| [Server](packages/loom_server/README.md) / [Client](packages/loom_client/README.md) | Authenticated HTTP API, and engine-independent applications and workers |
| [Service](packages/loom_service/README.md) | The durable server, as a release and Docker image |
| [Authoring](packages/loom_authoring/README.md) | CLI and MCP tools, diagnostics and deterministic fixtures |
| [Dashboard](packages/loom_dashboard/README.md) | Embeddable Phoenix LiveView interface |
| [Loom Code](packages/loom_code/README.md) | Coding workflows in Git worktrees, agent adapters and gated publication |
| [Airlock adapter](packages/loom_airlock/README.md) | Optional runtime admission and verified usage through the Airlock gateway |

## 📚 Documentation

| Task | Guide |
| --- | --- |
| Run your own workflows durably, with no Elixir | [Run Loom for your workflows](docs/durable-server.md) |
| Learn Loom step by step | [Illustrated user handbook](docs/user/guide.md) |
| Create, validate, test and deploy a workflow | [Authoring](docs/authoring.md) |
| Connect an agent or command-line client | [CLI and MCP tools](docs/tools.md) |
| Understand scopes, attempts, effects and recovery | [Concepts](docs/concepts.md) |
| Operate runs, approvals and settings | [Dashboard](docs/dashboard.md) |
| Integrate the service and workers | [HTTP API](packages/loom_server/API.md) and the SDKs above |
| Embed the engine | [Embedding](docs/embedding.md) |
| Run coding agents in Git worktrees | [Loom Code and agent adapters](docs/coding-workflows.md) |
| Configure, deploy and recover a host | [Configuration](docs/configuration.md), [operations](docs/operations.md), [HA](docs/high-availability.md) |

The [documentation index](docs/README.md) lists every guide and package reference.

## 🚦 Status

Loom is pre-1.0 and under active development; the latest release is
[v0.4.0](docs/releases/v0.4.0.md). Guides in this repository track `main`, so read them
from a tag to match that release. PostgreSQL is the only durable store.

Packages are consumed from this repository by path, tag or pinned Git revision; they are
not yet published to Hex, PyPI, npm or a public container registry. See the
[roadmap](docs/internal/roadmap.md) for what is shipped and what comes next.

## 🤝 Contributing

Contributions are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md) and the
[developer guide](docs/internal/development.md). Please read the
[Code of Conduct](CODE_OF_CONDUCT.md), and report vulnerabilities privately as described
in [SECURITY.md](SECURITY.md).

## 📜 License

Loom is licensed under the [Apache License 2.0](LICENSE).
Copyright (c) Abstract Machines.
