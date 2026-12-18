import {
  JoinPayload,
  RedeemSignInCodePayload,
  OrbisApi,
  StartApprovalRequestPayload,
  WaitApprovalRequestPayload,
} from "@orbis/contracts/http-api";
import { Deferred, Effect } from "effect";
import { HttpServerRequest, HttpServerResponse } from "effect/http";
import { HttpApiBuilder } from "effect/http-api";

import { collectApprovalKey, joinGroup, redeemSignInCode } from "../admin.js";
import { ClientAddress } from "../client-address.js";
import { LibraryError } from "../errors.js";
import type { RouteDeps } from "./deps.js";
import { fromAdminError, withFailureResponse } from "./support.js";

const EXPIRED_APPROVAL = "That sign-in request expired. Start again.";

const expiredApproval = () =>
  new LibraryError({ message: EXPIRED_APPROVAL, statusCode: 404 });

const invalidSignInCode = () =>
  new LibraryError({
    message: "That code is not valid. Get a new one.",
    statusCode: 404,
  });

/** Approval Codes and secrets are credentials: no proxy or browser may keep them. */
const uncached = <A>(body: A, status = 200) =>
  HttpServerResponse.jsonUnsafe(body, {
    headers: { "cache-control": "no-store" },
    status,
  });

export const signInGroup = ({
  approvalWaitMs,
  approvals,
  failedApproval,
  options,
  signInCodeNow,
  trustCall,
}: RouteDeps) =>
  HttpApiBuilder.group(OrbisApi, "signIn", (handlers) =>
    handlers
      .handleRaw("redeem", () =>
        withFailureResponse(
          Effect.gen(function* redeemCode() {
            const input = yield* HttpServerRequest.schemaBodyJson(
              RedeemSignInCodePayload
            );

            const signedIn = yield* trustCall((storePath) =>
              redeemSignInCode(storePath, input, signInCodeNow())
            );

            if (signedIn === null) {
              return yield* invalidSignInCode();
            }

            return HttpServerResponse.jsonUnsafe(signedIn);
          })
        )
      )
      .handleRaw("join", () =>
        withFailureResponse(
          Effect.gen(function* joinWithPasscode() {
            const input = yield* HttpServerRequest.schemaBodyJson(JoinPayload);

            const joined = yield* trustCall((storePath) =>
              joinGroup(storePath, input)
            );

            return HttpServerResponse.jsonUnsafe(joined, { status: 201 });
          })
        )
      )
      .handleRaw("startRequest", () =>
        withFailureResponse(
          Effect.gen(function* startApprovalRequest() {
            const input = yield* HttpServerRequest.schemaBodyJson(
              StartApprovalRequestPayload
            );

            const client = yield* ClientAddress;

            const started = yield* Effect.try({
              catch: fromAdminError,
              try: () => approvals.start(input, client),
            });

            return uncached(started, 201);
          })
        )
      )
      .handleRaw("waitRequest", () =>
        withFailureResponse(
          Effect.gen(function* waitForApproval() {
            const { secret } = yield* HttpServerRequest.schemaBodyJson(
              WaitApprovalRequestPayload
            );

            const watched = approvals.watch(secret);

            if (watched === null) {
              return yield* failedApproval(
                yield* ClientAddress,
                EXPIRED_APPROVAL
              );
            }

            const holdMs = Math.min(approvalWaitMs, watched.msLeft);
            options.observeApprovalWait?.(holdMs);
            yield* Deferred.await(watched.approved).pipe(
              Effect.timeoutOption(holdMs)
            );
            const outcome = approvals.collect(secret);

            if (outcome === null) {
              return yield* expiredApproval();
            }

            if (outcome.status === "pending") {
              return uncached({ status: "pending" });
            }

            const signedIn = yield* trustCall((storePath) =>
              collectApprovalKey(storePath, outcome.personId, outcome.label)
            );

            if (signedIn === null) {
              return yield* expiredApproval();
            }

            return uncached({ status: "approved", ...signedIn });
          })
        )
      )
  );
