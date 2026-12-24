import { randomBytes, randomInt } from "node:crypto";

import {
  GROUP_PASSCODE,
  normalizeSignInCode,
  SIGN_IN_CODE,
  SIGN_IN_CODE_ALPHABET,
} from "@orbis/contracts";
import { Data } from "effect";

import {
  hashToken,
  HOST_PERSON_ID,
  matchesTokenHash,
  mutateTrustStore,
  readTrustStrict,
} from "./identity.js";
import type { KeyRecord, PersonRecord, TrustStore } from "./identity.js";
import { epochMillisOf, isoOf, wallClockMillis } from "./wall-clock.js";

export class AdminError extends Data.TaggedError("AdminError")<{
  readonly message: string;
  readonly statusCode: number;
}> {
  constructor(statusCode: number, message: string) {
    super({ message, statusCode });
  }
}

const read = (path: string): TrustStore => readTrustStrict(path);

const requirePerson = (store: TrustStore, id: string): PersonRecord => {
  const person = store.people.find(
    (candidate) => candidate.id === id && !candidate.removed
  );

  if (!person) {
    throw new AdminError(404, "Person not found.");
  }

  return person;
};

export const listPeople = (path: string) =>
  read(path)
    .people.filter((person) => !person.removed)
    .map(({ id, username }) => ({ id, username }));

export const listKeys = (path: string, personId?: string) => {
  const store = read(path);

  if (personId !== undefined && personId !== "") {
    requirePerson(store, personId);
  }

  return store.keys
    .filter(
      (key) =>
        personId === undefined || personId === "" || key.personId === personId
    )
    .map(({ tokenHash: _hash, ...key }) => key);
};

export const listDevices = (
  path: string,
  personId: string,
  currentKeyId: string
) =>
  listKeys(path, personId)
    .filter((key) => key.scope !== "node")
    .map(({ addedAt, id, label, lastUsedAt }) => ({
      addedAt,
      current: id === currentKeyId,
      id,
      label,
      lastUsedAt,
    }));

const validUsername = (input: string) => {
  const username = input.trim();

  if (username === "" || username.length > 40) {
    throw new AdminError(400, "Choose a username with 1 to 40 characters.");
  }

  return username;
};

export const validLabel = (input: string) => {
  const label = input.trim();

  if (label === "" || label.length > 100) {
    throw new AdminError(400, "Choose a label with 1 to 100 characters.");
  }

  return label;
};

const newPerson = (store: TrustStore, username: string): PersonRecord => {
  if (
    store.people.some(
      (person) =>
        !person.removed &&
        person.username.toLowerCase() === username.toLowerCase()
    )
  ) {
    throw new AdminError(409, "That username is already in use.");
  }

  return {
    id: Buffer.from(randomBytes(8)).toString("hex"),
    removed: false,
    username,
  };
};

const newDailyKey = (personId: string, label: string, readOnly = false) => {
  const token = Buffer.from(randomBytes(32)).toString("base64url");

  const record: KeyRecord = {
    addedAt: isoOf(wallClockMillis()),
    id: Buffer.from(randomBytes(6)).toString("hex"),
    label,
    lastUsedAt: null,
    personId,
    readOnly,
    scope: "daily",
    tokenHash: hashToken(token),
  };

  const { tokenHash: _hash, ...publicKey } = record;

  return { created: { ...publicKey, token }, record };
};

export const addPerson = (path: string, input: string) => {
  const username = validUsername(input);

  return mutateTrustStore(
    path,
    () => read(path),
    (store) => {
      const person = newPerson(store, username);

      return {
        store: { ...store, people: [...store.people, person] },
        value: { id: person.id, username },
      };
    }
  );
};

export const addKey = (
  path: string,
  personId: string,
  input: { readonly label: string; readonly readOnly?: boolean }
) => {
  const label = validLabel(input.label);

  return mutateTrustStore(
    path,
    () => read(path),
    (store) => {
      requirePerson(store, personId);
      const key = newDailyKey(personId, label, input.readOnly);

      return {
        store: { ...store, keys: [...store.keys, key.record] },
        value: key.created,
      };
    }
  );
};

/**
 * Joins the Group with the Group Passcode (ADR 0020). The passcode is checked
 * before the username, so a wrong guess learns nothing about taken names.
 */
export const joinGroup = (
  path: string,
  input: {
    readonly label: string;
    readonly passcode: string;
    readonly username: string;
  }
) =>
  mutateTrustStore(
    path,
    () => read(path),
    (store) => {
      if (
        store.passcode === undefined ||
        store.passcode === null ||
        store.passcode === ""
      ) {
        throw new AdminError(403, "Joining is closed.");
      }

      // Compares normalized forms, so `abcd-efgh jkmn` matches `ABCDEFGHJKMN`.
      const presented = normalizeSignInCode(input.passcode);

      if (
        presented === "" ||
        !matchesTokenHash(
          hashToken(normalizeSignInCode(store.passcode)),
          presented
        )
      ) {
        throw new AdminError(403, "That passcode is not right.");
      }

      const person = newPerson(store, validUsername(input.username));
      const key = newDailyKey(person.id, validLabel(input.label));

      return {
        store: {
          ...store,
          keys: [...store.keys, key.record],
          people: [...store.people, person],
        },
        value: {
          key: key.created.token,
          person: { id: person.id, username: person.username },
        },
      };
    }
  );

const SIGN_IN_CODE_TTL_MS = 10 * 60 * 1000;

const randomCode = (length: number) =>
  Array.from(
    { length },
    () => SIGN_IN_CODE_ALPHABET[randomInt(SIGN_IN_CODE_ALPHABET.length)]
  ).join("");

const liveSignInCodes = (store: TrustStore, now: number) =>
  (store.signInCodes ?? []).filter(
    (code) => epochMillisOf(code.expiresAt) > now
  );

/** Issues a Person's Sign-in Code (ADR 0020), replacing their earlier one. */
export const issueSignInCode = (path: string, personId: string, now: number) =>
  mutateTrustStore(
    path,
    () => read(path),
    (store) => {
      requirePerson(store, personId);

      const others = liveSignInCodes(store, now).filter(
        (code) => code.personId !== personId
      );

      let code = randomCode(SIGN_IN_CODE.length);

      while (others.some((other) => other.code === code)) {
        code = randomCode(SIGN_IN_CODE.length);
      }

      const issued = {
        code,
        expiresAt: isoOf(now + SIGN_IN_CODE_TTL_MS),
      };

      return {
        store: { ...store, signInCodes: [...others, { ...issued, personId }] },
        value: issued,
      };
    }
  );

/**
 * Spends a Sign-in Code and adds the new device's key in one mutation, so a
 * code is never spent without a key. Null for an unknown or expired code, or
 * one whose Person was removed.
 */
export const redeemSignInCode = (
  path: string,
  input: { readonly code: string; readonly label: string },
  now: number
) => {
  const label = validLabel(input.label);
  const presented = normalizeSignInCode(input.code);

  return mutateTrustStore(
    path,
    () => read(path),
    (store) => {
      const live = liveSignInCodes(store, now);
      const found = live.find((code) => code.code === presented);

      const person = store.people.find(
        (candidate) => candidate.id === found?.personId && !candidate.removed
      );

      const signInCodes = live.filter((code) => code !== found);

      if (!person) {
        const pruned = signInCodes.length !== (store.signInCodes ?? []).length;

        return pruned
          ? { store: { ...store, signInCodes }, value: null }
          : { value: null };
      }

      const key = newDailyKey(person.id, label);

      return {
        store: { ...store, keys: [...store.keys, key.record], signInCodes },
        value: {
          key: key.created.token,
          person: { id: person.id, username: person.username },
        },
      };
    }
  );
};

/**
 * Adds a daily key for the Person who approved an Approval Request. Null when
 * that Person was removed after approving.
 */
export const collectApprovalKey = (
  path: string,
  personId: string,
  label: string
) =>
  mutateTrustStore(
    path,
    () => read(path),
    (store) => {
      const person = store.people.find(
        (candidate) => candidate.id === personId && !candidate.removed
      );

      if (!person) {
        return { value: null };
      }

      const key = newDailyKey(person.id, label);

      return {
        store: { ...store, keys: [...store.keys, key.record] },
        value: {
          key: key.created.token,
          person: { id: person.id, username: person.username },
        },
      };
    }
  );

export const readPasscode = (path: string) => ({
  passcode: read(path).passcode ?? null,
});

const storePasscode = (path: string, passcode: string | null) =>
  mutateTrustStore(
    path,
    () => read(path),
    (store) => ({ store: { ...store, passcode }, value: { passcode } })
  );

/**
 * Opens joining with a fresh random Group Passcode (ADR 0020), so the one
 * shared before stops working. The Host never chooses it: the passcode alone
 * stands between the public API and open sign-up.
 */
export const newPasscode = (path: string) =>
  storePasscode(path, randomCode(GROUP_PASSCODE.length));

export const closeJoining = (path: string) => storePasscode(path, null);

// With `ownerId`, only that Person's device keys match, and every other key
// answers the same 404 as a missing one.
export const revokeKey = (path: string, id: string, ownerId?: string) =>
  mutateTrustStore(
    path,
    () => read(path),
    (store) => {
      const key = store.keys.find(
        (candidate) =>
          candidate.id === id &&
          (ownerId === undefined ||
            (candidate.personId === ownerId && candidate.scope !== "node"))
      );

      if (!key) {
        throw new AdminError(404, "Key not found.");
      }

      const { tokenHash: _hash, ...publicKey } = key;

      return {
        store: {
          ...store,
          keys: store.keys.filter((candidate) => candidate.id !== id),
        },
        value: publicKey,
      };
    }
  );

/** The id by which a device names itself, because no device is told the id of its own key. */
export const CURRENT_DEVICE = "current";

export const revokeDevice = (
  path: string,
  personId: string,
  currentKeyId: string,
  deviceId: string
) => {
  const { addedAt, id, label, lastUsedAt } = revokeKey(
    path,
    deviceId === CURRENT_DEVICE ? currentKeyId : deviceId,
    personId
  );

  return { addedAt, current: id === currentKeyId, id, label, lastUsedAt };
};

export const removePerson = (path: string, id: string) => {
  if (id === HOST_PERSON_ID) {
    throw new AdminError(400, "Host cannot be removed.");
  }

  return mutateTrustStore(
    path,
    () => read(path),
    (store) => {
      const person = store.people.find((candidate) => candidate.id === id);

      if (!person) {
        throw new AdminError(404, "Person not found.");
      }

      return {
        store: {
          ...store,
          keys: store.keys.filter((key) => key.personId !== id),
          people: store.people.map((candidate) =>
            candidate.id === id ? { ...candidate, removed: true } : candidate
          ),
          signInCodes: (store.signInCodes ?? []).filter(
            (code) => code.personId !== id
          ),
        },
        value: { id: person.id, username: person.username },
      };
    }
  );
};
