# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

unless System.get_env("LOOM_PG_REMOTE_TEST") == "1" do
  raise "Remote host tests require disposable PostgreSQL databases; run python3 scripts/check_remote_host.py from the repository root"
end

Code.require_file("../scripts/database.exs", __DIR__)
ExUnit.start()
