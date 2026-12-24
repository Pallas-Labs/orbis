import { Schema } from "effect";

import type { decodeTrust, TrustStore } from "../../server/src/identity.js";
import { configureTrustStorage } from "../../server/src/trust-storage.js";

// decodeTrust checks each filter; this only reads the stored JSON text.
const parseFilters = Schema.decodeSync(Schema.fromJsonString(Schema.Unknown));

// oxlint-disable-next-line orbis/no-shared-pending-cache -- maps a Group name to its Durable Object storage, registered once by the Group's constructor; it holds no pending work.
const stores = new Map<string, DurableObjectStorage>();

const storageFor = (target: string) => {
  const storage = stores.get(target);

  if (!storage) {
    throw new Error("Group trust storage is unavailable.");
  }

  return storage;
};

const readStore = (
  storage: DurableObjectStorage,
  decode: typeof decodeTrust
): TrustStore => {
  const people = storage.sql
    .exec<{
      id: string;
      username: string;
      removed: number;
      social: number;
      autoDownload: number;
      filters: string;
    }>(
      // bounded-read: the trust snapshot holds every Person; the Group is the Host and friends.
      "SELECT id, username, removed, social, auto_download AS autoDownload, filters FROM people ORDER BY rowid"
    )
    .toArray()
    .map((person) => ({
      ...person,
      autoDownload: Boolean(person.autoDownload),
      filters: parseFilters(person.filters),
      removed: Boolean(person.removed),
      social: Boolean(person.social),
    }));

  const keys = storage.sql
    .exec<{ readOnly: number }>(
      // bounded-read: the trust snapshot holds every API key, a few for each Person.
      "SELECT id, digest AS tokenHash, label, scope, person_id AS personId, added_at AS addedAt, last_used_at AS lastUsedAt, EXISTS (SELECT 1 FROM read_only_keys WHERE key_id = api_keys.id) AS readOnly FROM api_keys ORDER BY rowid"
    )
    .toArray()
    .map((key) => ({ ...key, readOnly: Boolean(key.readOnly) }));

  const [settings] = storage.sql
    .exec<{ passcode: string | null }>(
      "SELECT passcode FROM group_settings WHERE id = 1 LIMIT 1"
    )
    .toArray();

  const signInCodes = storage.sql
    .exec(
      // bounded-read: the trust snapshot holds every sign-in code; each lasts minutes, one at a time for each Person.
      "SELECT code, person_id AS personId, expires_at AS expiresAt FROM sign_in_codes ORDER BY rowid"
    )
    .toArray();

  return decode({
    keys,
    passcode: settings?.passcode ?? null,
    people,
    signInCodes,
    version: 2,
  });
};

const writeStore = (storage: DurableObjectStorage, store: TrustStore) => {
  storage.sql.exec("DELETE FROM sign_in_codes");
  storage.sql.exec("DELETE FROM read_only_keys");
  storage.sql.exec("DELETE FROM api_keys");
  storage.sql.exec("DELETE FROM people");

  for (const person of store.people) {
    storage.sql.exec(
      "INSERT INTO people (id, username, removed, social, auto_download, filters) VALUES (?, ?, ?, ?, ?, ?)",
      person.id,
      person.username,
      Number(person.removed),
      Number(person.social ?? false),
      Number(person.autoDownload ?? true),
      JSON.stringify(person.filters ?? [])
    );
  }

  for (const key of store.keys) {
    storage.sql.exec(
      "INSERT INTO api_keys (id, digest, label, scope, person_id, added_at, last_used_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
      key.id,
      key.tokenHash,
      key.label,
      key.scope,
      key.personId,
      key.addedAt,
      key.lastUsedAt
    );

    if (key.readOnly === true) {
      storage.sql.exec(
        "INSERT INTO read_only_keys (key_id) VALUES (?)",
        key.id
      );
    }
  }

  for (const code of store.signInCodes ?? []) {
    storage.sql.exec(
      "INSERT INTO sign_in_codes (code, person_id, expires_at) VALUES (?, ?, ?)",
      code.code,
      code.personId,
      code.expiresAt
    );
  }

  storage.sql.exec(
    "INSERT OR REPLACE INTO group_settings (id, passcode) VALUES (1, ?)",
    store.passcode ?? null
  );
};

export const registerTrustStorage = (
  target: string,
  storage: DurableObjectStorage
) => {
  stores.set(target, storage);
  configureTrustStorage({
    initialize: ({ target: name, decode }) => {
      readStore(storageFor(name), decode);
    },
    mutate: (name, decode, change) => {
      const selected = storageFor(name);

      return selected.transactionSync(() => {
        const result = change(readStore(selected, decode));

        if (result.store) {
          writeStore(selected, result.store);
        }

        return result.value;
      });
    },
    read: (name, decode) => readStore(storageFor(name), decode),
  });
};
