// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func everyKind() *Workflow {
	leaf := NewWorkflow("leaf", "1").Operation("echo", "leaf.echo", "1")
	return NewWorkflow("every-kind", "1").
		With("description", "Every step kind, built the same way by each SDK.").
		With("input_schema", map[string]any{"type": "object"}).
		Limit("max_steps", 32).
		Operation("plan", "agent.plan", "1", Input(map[string]any{"n": 1}),
			Set("retry", map[string]any{"max_attempts": 3, "initial_delay_ms": 100}),
			Set("output_schema", map[string]any{"type": "object"}), Set("timeout_ms", 60000),
			Set("spawn", map[string]any{"max_children": 2, "definitions": []any{map[string]any{"name": "leaf", "definition": leaf}}})).
		Gate("review", "default", After("plan")).
		Wait("approval", "approved", time.Hour, After("review"), Set("on_timeout", "continue")).
		Sleep("nap", time.Second, After("approval")).
		Child("sub", leaf, Input(map[string]any{"x": 1}), After("nap")).
		Map("each", "plan", []string{"items"}, leaf, 10, After("plan"), Set("on_item_failure", "continue")).
		Loop("refine", OperationCall{Operation: "agent.gen", Version: "1"}, OperationCall{Operation: "agent.check", Version: "1"},
			3, 2, After("sub")).
		Operation("done", "agent.done", "1", After("refine", "each", "approval"),
			Set("run_if", map[string]any{"step": "approval", "path": []string{"timed_out"}, "equals": false}))
}

// canonical re-encodes JSON through generic values, so key order and numbers compare equal.
func canonical(t *testing.T, raw []byte) string {
	t.Helper()
	v, err := decodeNumbers(raw)
	if err != nil {
		t.Fatal(err)
	}
	out, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return string(out)
}

func TestWorkflowBuilderGivesTheSharedDefinitionEverySDKGives(t *testing.T) {
	golden, err := os.ReadFile(filepath.Join("..", "..", "scripts", "fixtures", "definitions", "every_kind.json"))
	if err != nil {
		t.Fatal(err)
	}
	built, err := json.Marshal(everyKind())
	if err != nil {
		t.Fatal(err)
	}
	if got, want := canonical(t, built), canonical(t, golden); got != want {
		t.Fatalf("definition differs:\n got %s\nwant %s", got, want)
	}
}

func TestWorkflowChecksIDsDependenciesAndCycles(t *testing.T) {
	for name, w := range map[string]*Workflow{
		"already defined": NewWorkflow("w", "1").Sleep("a", time.Second).Sleep("a", time.Second),
		"unknown step":    NewWorkflow("w", "1").Sleep("a", time.Second, After("nope")),
		"cycle":           NewWorkflow("w", "1").Sleep("a", time.Second, After("b")).Sleep("b", time.Second, After("a")),
		"no steps":        NewWorkflow("w", "1"),
	} {
		if _, err := w.Definition(); err == nil || !strings.Contains(err.Error(), name) {
			t.Fatalf("%s: %v", name, err)
		}
	}
}

func TestWorkflowsAreSavedAndExported(t *testing.T) {
	dir := t.TempDir()
	paths, err := ExportWorkflows(dir, everyKind())
	if err != nil || len(paths) != 1 || filepath.Base(paths[0]) != "every-kind-1.json" {
		t.Fatalf("export %v %v", paths, err)
	}
	if _, err := ExportWorkflows(dir, everyKind(), everyKind()); err == nil {
		t.Fatal("two workflows with one name and version were exported")
	}
}
