// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

// Workflow builds a workflow-v1 definition in code, next to its handlers; Save
// writes the JSON a Loom host or dev server loads. Definitions are deployment
// configuration: Loom loads them at startup and never accepts them over its API.
//
//	research := loom.NewWorkflow("research", "1").
//		Operation("plan", "agent.plan", "1", loom.Set("retry", map[string]any{"max_attempts": 3})).
//		Wait("approval", "approved", 24*time.Hour, loom.After("plan"), loom.Set("on_timeout", "continue")).
//		Operation("write", "agent.write", "1", loom.After("approval"))
//	path, err := research.Save("workflows")
//
// Step options: After (dependencies), Input, and Set for any other workflow-v1
// field of the step kind (run_if, retry, output_schema, timeout_ms, ...). Nested
// definitions (Child, Map, an operation's spawn) may be *Workflow values.
type Workflow struct {
	Name              string
	DefinitionVersion string
	PolicyVersion     string
	Limits            map[string]int64
	// Options are the other top-level fields: description, input_schema, flow,
	// cancel_on, on_failure, admission_policy, sticky, versioning.
	Options map[string]any

	steps []map[string]any
	err   error
}

// DefaultLimits are used when a definition sets none; Limit overrides one.
var DefaultLimits = map[string]int64{"max_steps": 64, "max_attempts": 3, "max_duration_ms": 86_400_000,
	"max_output_bytes": 65_536, "max_cost_microunits": 0}

// NewWorkflow starts a definition with policy version "1" and DefaultLimits.
func NewWorkflow(name, definitionVersion string) *Workflow {
	limits := map[string]int64{}
	for k, v := range DefaultLimits {
		limits[k] = v
	}
	return &Workflow{Name: name, DefinitionVersion: definitionVersion, PolicyVersion: "1", Limits: limits,
		Options: map[string]any{}}
}

// Limit sets one limit (max_steps, max_attempts, max_duration_ms, max_output_bytes,
// max_cost_microunits, max_tokens).
func (w *Workflow) Limit(name string, value int64) *Workflow { w.Limits[name] = value; return w }

// With sets a top-level field, such as "description" or "input_schema".
func (w *Workflow) With(field string, value any) *Workflow { w.Options[field] = value; return w }

// StepOption sets a field of one step.
type StepOption func(step map[string]any)

// After makes the step depend on the given steps.
func After(ids ...string) StepOption {
	return func(step map[string]any) { step["dependencies"] = append(step["dependencies"].([]string), ids...) }
}

// Input sets the step's static input.
func Input(v any) StepOption { return func(step map[string]any) { step["input"] = v } }

// Set sets any other workflow-v1 field of the step.
func Set(field string, value any) StepOption {
	return func(step map[string]any) { step[field] = value }
}

// Operation runs a registered operation (a worker's handler).
func (w *Workflow) Operation(id, operation, version string, opts ...StepOption) *Workflow {
	return w.step(id, "operation", map[string]any{"operation": operation, "operation_version": version, "input": map[string]any{}}, opts)
}

// Wait waits for a signal; Set("on_timeout", "continue") outputs {"timed_out": true}.
func (w *Workflow) Wait(id, signal string, timeout time.Duration, opts ...StepOption) *Workflow {
	return w.step(id, "wait", map[string]any{"signal_name": signal, "timeout_ms": timeout.Milliseconds()}, opts)
}

// Sleep pauses without a worker.
func (w *Workflow) Sleep(id string, d time.Duration, opts ...StepOption) *Workflow {
	return w.step(id, "sleep", map[string]any{"duration_ms": d.Milliseconds()}, opts)
}

// Gate is an approval gate decided by an authorized reviewer under the named policy.
func (w *Workflow) Gate(id, policy string, opts ...StepOption) *Workflow {
	return w.step(id, "gate", map[string]any{"policy": policy}, opts)
}

// Child runs another definition (a *Workflow or a map) as a child run.
func (w *Workflow) Child(id string, definition any, opts ...StepOption) *Workflow {
	return w.step(id, "child", map[string]any{"definition": definition, "input": map[string]any{}}, opts)
}

// Map runs definition once per item of the list at path in step's output.
func (w *Workflow) Map(id, step string, path []string, definition any, maxItems int, opts ...StepOption) *Workflow {
	return w.step(id, "map", map[string]any{"over": map[string]any{"step": step, "path": path}, "definition": definition,
		"max_items": maxItems}, opts)
}

// OperationCall names an operation and its input, for Loop.
type OperationCall struct {
	Operation string `json:"operation"`
	Version   string `json:"operation_version"`
	Input     any    `json:"input"`
}

// Loop generates and verifies until the verifier is satisfied.
func (w *Workflow) Loop(id string, generate, verify OperationCall, maxIterations, maxNoProgress int, opts ...StepOption) *Workflow {
	if generate.Input == nil {
		generate.Input = map[string]any{}
	}
	if verify.Input == nil {
		verify.Input = map[string]any{}
	}
	return w.step(id, "loop", map[string]any{"generate": generate, "verify": verify, "max_iterations": maxIterations,
		"max_no_progress": maxNoProgress}, opts)
}

// Service calls a workflow another team exposes as a service.
func (w *Workflow) Service(id, service string, opts ...StepOption) *Workflow {
	return w.step(id, "service", map[string]any{"service": service}, opts)
}

func (w *Workflow) step(id, kind string, fields map[string]any, opts []StepOption) *Workflow {
	for _, s := range w.steps {
		if s["id"] == id && w.err == nil {
			w.err = fmt.Errorf("loom: step %q is already defined", id)
		}
	}
	step := map[string]any{"id": id, "kind": kind, "dependencies": []string{}}
	for k, v := range fields {
		step[k] = v
	}
	for _, opt := range opts {
		opt(step)
	}
	w.steps = append(w.steps, step)
	return w
}

// Definition is the workflow-v1 definition. It checks step IDs and dependencies;
// the server checks the rest (Validate).
func (w *Workflow) Definition() (map[string]any, error) {
	if w.err != nil {
		return nil, w.err
	}
	if len(w.steps) == 0 {
		return nil, fmt.Errorf("loom: workflow %q has no steps", w.Name)
	}
	deps := map[string][]string{}
	for _, s := range w.steps {
		deps[s["id"].(string)] = s["dependencies"].([]string)
	}
	for id, ds := range deps {
		for _, d := range ds {
			if _, ok := deps[d]; !ok {
				return nil, fmt.Errorf("loom: step %q depends on unknown step %q", id, d)
			}
		}
	}
	if err := acyclic(w.steps, deps); err != nil {
		return nil, err
	}
	def := map[string]any{"schema_version": 1, "name": w.Name, "definition_version": w.DefinitionVersion,
		"policy_version": w.PolicyVersion, "limits": w.Limits}
	for k, v := range w.Options {
		def[k] = v
	}
	steps := make([]any, len(w.steps))
	for i, s := range w.steps {
		steps[i] = s
	}
	def["steps"] = steps
	out, err := plainDefinition(def)
	if err != nil {
		return nil, err
	}
	return out.(map[string]any), nil
}

// MarshalJSON gives the definition, so json.Marshal(workflow) works.
func (w *Workflow) MarshalJSON() ([]byte, error) {
	def, err := w.Definition()
	if err != nil {
		return nil, err
	}
	return json.Marshal(def)
}

// Filename is "<name>-<version>.json".
func (w *Workflow) Filename() string {
	return safeName(w.Name) + "-" + safeName(w.DefinitionVersion) + ".json"
}

// Save writes the definition to dir as Filename and returns the path.
func (w *Workflow) Save(dir string) (string, error) {
	def, err := w.Definition()
	if err != nil {
		return "", err
	}
	data, err := json.MarshalIndent(def, "", "  ")
	if err != nil {
		return "", err
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", err
	}
	path := filepath.Join(dir, w.Filename())
	return path, os.WriteFile(path, append(data, '\n'), 0o644)
}

// Validate returns the server's validation report: valid, diagnostics and
// definition_digest, from its structure checks and the operations it can see.
func (w *Workflow) Validate(ctx context.Context, client *Client) (map[string]any, error) {
	def, err := w.Definition()
	if err != nil {
		return nil, err
	}
	var report map[string]any
	return report, client.Post(ctx, "/v1/authoring/validate", map[string]any{"definition": def}, &report)
}

// ExportWorkflows writes every workflow to dir and returns the paths.
func ExportWorkflows(dir string, workflows ...*Workflow) ([]string, error) {
	seen := map[string]bool{}
	var paths []string
	for _, w := range workflows {
		if seen[w.Filename()] {
			return nil, fmt.Errorf("loom: two workflows are %s@%s", w.Name, w.DefinitionVersion)
		}
		seen[w.Filename()] = true
		path, err := w.Save(dir)
		if err != nil {
			return nil, err
		}
		paths = append(paths, path)
	}
	return paths, nil
}

// plainDefinition turns nested *Workflow values into their definitions.
func plainDefinition(v any) (any, error) {
	switch t := v.(type) {
	case *Workflow:
		return t.Definition()
	case map[string]any:
		out := make(map[string]any, len(t))
		for k, x := range t {
			y, err := plainDefinition(x)
			if err != nil {
				return nil, err
			}
			out[k] = y
		}
		return out, nil
	case []any:
		out := make([]any, len(t))
		for i, x := range t {
			y, err := plainDefinition(x)
			if err != nil {
				return nil, err
			}
			out[i] = y
		}
		return out, nil
	case []map[string]any:
		out := make([]any, len(t))
		for i, x := range t {
			y, err := plainDefinition(x)
			if err != nil {
				return nil, err
			}
			out[i] = y
		}
		return out, nil
	}
	return v, nil
}

func acyclic(steps []map[string]any, deps map[string][]string) error {
	state := map[string]int{}
	var visit func(node string, path []string) error
	visit = func(node string, path []string) error {
		switch state[node] {
		case 2:
			return nil
		case 1:
			return errors.New("loom: steps depend on each other in a cycle: " + strings.Join(append(path, node), " -> "))
		}
		state[node] = 1
		for _, d := range deps[node] {
			if err := visit(d, append(path, node)); err != nil {
				return err
			}
		}
		state[node] = 2
		return nil
	}
	for _, s := range steps {
		if err := visit(s["id"].(string), nil); err != nil {
			return err
		}
	}
	return nil
}

var unsafeName = regexp.MustCompile(`[^A-Za-z0-9._-]`)

func safeName(s string) string { return unsafeName.ReplaceAllString(s, "_") }
