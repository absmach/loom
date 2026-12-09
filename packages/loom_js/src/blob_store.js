// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// A blob store for offloadingCodec: offloaded values as files named by their
// SHA-256 in a directory (a local or shared filesystem), written atomically.
import { mkdir, readFile, rename, stat, writeFile } from "node:fs/promises";
import { randomUUID } from "node:crypto";
import { join } from "node:path";

const KEY = /^[0-9a-f]{64}$/;

export function fileBlobStore(directory) {
  const ready = mkdir(directory, { recursive: true });
  const path = (key) => {
    if (!KEY.test(key)) throw new TypeError("blob keys are SHA-256 hex digests");
    return join(directory, key);
  };
  return {
    async put(key, bytes) {
      await ready;
      const target = path(key);
      try {
        await stat(target);
        return;
      } catch {
        // Not stored yet.
      }
      const tmp = join(directory, `.blob-${randomUUID()}`);
      await writeFile(tmp, bytes);
      await rename(tmp, target);
    },
    async get(key) {
      await ready;
      return readFile(path(key));
    },
  };
}
