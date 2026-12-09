// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Test-only module hook: resolves "react" to a minimal stand-in, so the hooks
// can be exercised without installing React.
export async function resolve(specifier, context, next) {
  if (specifier === "react") return { url: new URL("./fake_react.js", import.meta.url).href, shortCircuit: true };
  return next(specifier, context);
}
