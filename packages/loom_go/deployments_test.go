// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"
)

// Against a running dev server (LOOM_DEV_URL; see scripts/check_python_worker.py): a
// workflow is deployed, refused when changed, started and retired.
func TestDeployments(t *testing.T) {
	url := os.Getenv("LOOM_DEV_URL")
	if url == "" {
		t.Skip("LOOM_DEV_URL is not set")
	}
	ctx, client := context.Background(), NewClient(url, "dev")
	name := fmt.Sprintf("go/%d", time.Now().UnixNano())
	definition := func(steps int) any {
		return map[string]any{"schema_version": 1, "name": name, "definition_version": "1", "policy_version": "1",
			"limits": map[string]any{"max_steps": steps, "max_attempts": 1, "max_duration_ms": 60000,
				"max_output_bytes": 4096, "max_cost_microunits": 0},
			"steps": []any{map[string]any{"id": "ask", "kind": "operation", "dependencies": []string{},
				"operation": "sdk.go", "operation_version": "1", "input": map[string]any{}}}}
	}
	deploy := func(steps int, dry bool) (map[string]any, error) {
		return client.Deploy(ctx, Deployment{Workflows: []any{definition(steps)}, DryRun: dry})
	}
	deployed := func(out map[string]any, err error) int {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
		return len(out["deployed"].([]any))
	}
	if n := deployed(deploy(1, true)); n != 1 {
		t.Fatalf("a dry run would deploy %d", n)
	}
	if _, err := client.GetDeployment(ctx, name, "1"); ErrorCode(err) != "not_found" {
		t.Fatalf("after a dry run: %v", err)
	}
	if n := deployed(deploy(1, false)); n != 1 {
		t.Fatalf("deployed %d", n)
	}
	if n := deployed(deploy(1, false)); n != 0 {
		t.Fatalf("the same again deployed %d", n)
	}
	one, err := client.GetDeployment(ctx, name, "1")
	if err != nil || one["definition"].(map[string]any)["name"] != name {
		t.Fatalf("read back %v %v", one, err)
	}
	_, err = deploy(2, false)
	var refused *Error
	if !errors.As(err, &refused) || refused.Code != "deployment_refused" || !strings.Contains(string(refused.Body), "version_changed") {
		t.Fatalf("changed content: %v", err)
	}
	start := func(id string) error {
		_, err := client.Submit(ctx, Submission{CommandID: name + id, Workflow: name, Version: "1", Input: map[string]any{}})
		return err
	}
	if err := start("-1"); err != nil {
		t.Fatal(err)
	}
	if _, err := client.Retire(ctx, [2]string{name, "1"}); err != nil {
		t.Fatal(err)
	}
	if err := start("-2"); ErrorCode(err) != "unknown_workflow" {
		t.Fatalf("a retired version: %v", err)
	}
	list, err := client.Deployments(ctx)
	if err != nil || len(list["retired"].([]any)) == 0 {
		t.Fatalf("list %v %v", list, err)
	}
}
