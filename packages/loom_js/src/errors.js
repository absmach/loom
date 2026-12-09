// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Errors shared by the client, the stream reader and the worker.

/** A request Loom answered with an error. `code` is Loom's error code. */
export class LoomError extends Error {
  constructor(status, code, body = null) {
    super(`Loom returned ${status}: ${code ?? ""}`.trim());
    this.name = "LoomError";
    this.status = status;
    this.code = code;
    this.body = body;
  }
}

/** No reply was received. The request may or may not have been applied. */
export class TransportError extends Error {
  constructor(message, cause) {
    super(message, { cause });
    this.name = "TransportError";
  }
}
