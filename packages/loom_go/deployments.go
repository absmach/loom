// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"context"
	"net/url"
)

// Deployment is a set of workflow versions to add to a running server.
type Deployment struct {
	// Workflows are workflow-v1 definitions.
	Workflows []any
	// Operations sets how new operations run, by "name@version".
	Operations map[string]any
	// DryRun only reports what would happen.
	DryRun bool
}

// Deploy deploys workflows with an operator token. Repeating a deployment changes
// nothing. A refusal is an *Error with code "deployment_refused" that lists every problem.
func (c *Client) Deploy(ctx context.Context, d Deployment) (map[string]any, error) {
	if d.Workflows == nil {
		d.Workflows = []any{}
	}
	if d.Operations == nil {
		d.Operations = map[string]any{}
	}
	var out map[string]any
	return out, c.Post(ctx, "/v1/deployments",
		map[string]any{"workflows": d.Workflows, "operations": d.Operations, "dry_run": d.DryRun}, &out)
}

// Retire stops new runs of versions deployed with Deploy, given as {name, version}.
func (c *Client) Retire(ctx context.Context, workflows ...[2]string) (map[string]any, error) {
	var out map[string]any
	return out, c.Post(ctx, "/v1/deployments/retire", map[string]any{"workflows": workflows}, &out)
}

// Deployments lists the deployed versions, the last retired ones, the operations, and
// what became of the server's folder.
func (c *Client) Deployments(ctx context.Context) (map[string]any, error) {
	var out map[string]any
	return out, c.Get(ctx, "/v1/deployments", &out)
}

// GetDeployment reads one version with its definition, also when it was retired.
func (c *Client) GetDeployment(ctx context.Context, name, version string) (map[string]any, error) {
	var out map[string]any
	return out, c.Get(ctx, "/v1/deployments/"+url.PathEscape(name)+"/"+url.PathEscape(version), &out)
}
