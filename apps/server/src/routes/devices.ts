import {
  ApprovalCodePayload,
  OrbisApi,
  SetCaller,
} from "@orbis/contracts/http-api";
import { Effect } from "effect";
import { HttpServerRequest, HttpServerResponse } from "effect/http";
import { HttpApiBuilder } from "effect/http-api";

import { listDevices, revokeDevice } from "../admin.js";
import { ClientAddress } from "../client-address.js";
import { LibraryError } from "../errors.js";
import type { RouteDeps } from "./deps.js";
import { tooManyAttemptsFailure, withFailureResponse } from "./support.js";

export const devicesGroup = ({
  approvals,
  attempts,
  clearRevokedPresence,
  failedApproval,
  issueCodeFor,
  trustCall,
}: RouteDeps) => {
  // Devices act for the Person behind a key. A stream grant has no key, so
  // it is refused.
  const deviceCall = Effect.fn("App.deviceCall")(
    function* authorizedDeviceAction<A>(
      action: (storePath: string, personId: string, keyId: string) => A
    ) {
      const caller = yield* SetCaller;
      const { keyId } = caller;

      if (keyId === null) {
        return yield* new LibraryError({
          message: "Sign in with a device key.",
          statusCode: 403,
        });
      }

      return yield* trustCall((storePath) =>
        action(storePath, caller.person.id, keyId)
      );
    }
  );

  // Only a signed-in device approves, and a client or Group over the
  // failed-attempt limit is refused before the lookup, so it cannot learn
  // that a guess was right.
  const approverCall = Effect.fn("App.approverCall")(function* approverAction(
    action: (
      code: string,
      personId: string
    ) => ReturnType<typeof approvals.find>
  ) {
    const caller = yield* SetCaller;

    if (caller.keyId === null) {
      return yield* new LibraryError({
        message: "Sign in with a device key.",
        statusCode: 403,
      });
    }

    const client = yield* ClientAddress;

    if (attempts.refusing(client)) {
      return yield* tooManyAttemptsFailure();
    }

    const input = yield* HttpServerRequest.schemaBodyJson(ApprovalCodePayload);
    const found = action(input.code, caller.person.id);

    if (found === null) {
      return yield* failedApproval(
        client,
        "No device is waiting with that code."
      );
    }

    return HttpServerResponse.jsonUnsafe(found);
  });

  return HttpApiBuilder.group(OrbisApi, "devices", (handlers) =>
    handlers
      .handleRaw("list", () =>
        withFailureResponse(
          Effect.map(deviceCall(listDevices), (devices) => ({ devices }))
        )
      )
      .handleRaw("revoke", ({ params }) =>
        withFailureResponse(
          deviceCall((storePath, personId, keyId) =>
            revokeDevice(storePath, personId, keyId, params.id)
          ).pipe(Effect.tap(() => clearRevokedPresence(params.id)))
        )
      )
      .handleRaw("signInCode", () =>
        withFailureResponse(
          Effect.gen(function* issueOwnSignInCode() {
            const { person } = yield* SetCaller;

            return yield* issueCodeFor(person.id);
          })
        )
      )
      .handleRaw("findSignInRequest", () =>
        withFailureResponse(approverCall(approvals.find))
      )
      .handleRaw("approveSignInRequest", () =>
        withFailureResponse(approverCall(approvals.approve))
      )
  );
};
