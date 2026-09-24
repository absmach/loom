-- Receiver incarnation belongs to its receipt ledger, not to the VM or endpoint.
-- Existing receipts are not assigned a new identity by this additive migration.
CREATE TABLE loom.receiver_identities (
  namespace bytea PRIMARY KEY REFERENCES loom.effect_namespaces,
  receiver_id text NOT NULL UNIQUE CHECK (receiver_id ~ '^receiver-[0-9a-f]{32}$')
);
