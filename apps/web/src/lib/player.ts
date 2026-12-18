import type { PresenceAction, SetId } from "@orbis/contracts";
import { Duration, Effect } from "effect";

import { callOrbis } from "@/lib/orbis";
import type { ApiResult, Credentials } from "@/lib/orbis";

/** Playback Position bounds the API accepts, in seconds (one week). */
const MAX_POSITION = 604_800;

export const playSet = async (credentials: Credentials, setId: SetId) =>
  await callOrbis(credentials, (client) =>
    client.queue.play({ payload: { setId } })
  );

export const readQueue = async (credentials: Credentials) =>
  await callOrbis(credentials, (client) => client.queue.read());

export const playPlaylist = async (
  credentials: Credentials,
  playlistId: string
) =>
  await callOrbis(credentials, (client) =>
    client.queue.replaceWithPlaylist({ payload: { playlistId } })
  );

export const queueSet = async (
  credentials: Credentials,
  setId: SetId,
  placement: "next" | "end"
) =>
  await callOrbis(credentials, (client) =>
    client.queue.insert({ payload: { placement, setId } })
  );

/** How long the player waits before it sends a completion that got no answer again. */
const COMPLETION_WAITS_MS: readonly number[] = [1000, 2000, 4000];

const completeOnce = async (credentials: Credentials, setId: SetId) =>
  await callOrbis(credentials, (client) =>
    client.queue.complete({ payload: { setId } })
  );

/**
 * Whether a call that failed this way may succeed when sent again: no answer came, or the service
 * was busy or broken rather than refusing the call.
 */
export const mayOutlast = (result: ApiResult<unknown>): boolean =>
  !result.ok &&
  (result.failure === "unreachable" ||
    result.failure === "limited" ||
    (result.status ?? 0) >= 500);

const completeAfter = async (
  credentials: Credentials,
  setId: SetId,
  waits: readonly number[]
): Promise<Awaited<ReturnType<typeof completeOnce>>> => {
  const completed = await completeOnce(credentials, setId);
  const [wait, ...later] = waits;

  if (!mayOutlast(completed) || wait === undefined) {
    return completed;
  }

  await Effect.runPromise(Effect.sleep(Duration.millis(wait)));

  return await completeAfter(credentials, setId, later);
};

/**
 * Tells Orbis a Set played out. Orbis counts a completion once, by whether the Set is still the
 * active one, so a completion is safe to repeat: one that gets no answer, a 429 or a 5xx is sent
 * again up to three times before the player gives up. Without that, one dropped request at the
 * end of a Set stops the queue.
 */
export const completeSet = async (credentials: Credentials, setId: SetId) =>
  await completeAfter(credentials, setId, COMPLETION_WAITS_MS);

export const sendPresence = async (
  credentials: Credentials,
  action: PresenceAction
) =>
  await callOrbis(credentials, (client) => {
    // The generated client types each payload member as its own request object,
    // so the action dispatches on its kind before the call.
    switch (action.kind) {
      case "play": {
        return client.presence.act({ payload: action });
      }

      case "pause": {
        return client.presence.act({ payload: action });
      }

      case "stop": {
        return client.presence.act({ payload: action });
      }

      case "renew": {
        return client.presence.act({ payload: action });
      }

      default: {
        const exhaustive: never = action;

        return exhaustive;
      }
    }
  });

export const reportPosition = async (
  credentials: Credentials,
  setId: SetId,
  seconds: number
) =>
  await callOrbis(credentials, (client) =>
    client.library.setPosition({
      params: { id: setId },
      payload: {
        seconds: Math.max(0, Math.min(MAX_POSITION, seconds)),
        // The service draws the day of this Person's Listening Time in it.
        timeZone: Intl.DateTimeFormat().resolvedOptions().timeZone,
      },
    })
  );

/**
 * A stream grant's audio URL on the API. An `<audio>` element cannot send the key,
 * so the API signs one Set's audio route for a day (ADR 0007); the page accepts
 * only a grant for exactly that route.
 */
export const streamUrl = async (
  credentials: Credentials,
  setId: SetId
): Promise<ApiResult<string>> => {
  const grant = await callOrbis(credentials, (client) =>
    client.sets.audioGrant({ params: { id: setId } })
  );

  if (!grant.ok) {
    return grant;
  }

  const granted = new URL(grant.value.url, "http://grant.invalid");

  if (
    granted.origin !== "http://grant.invalid" ||
    granted.pathname !== `/sets/${encodeURIComponent(setId)}/audio`
  ) {
    return { failure: "failed", ok: false, status: undefined };
  }

  return {
    ok: true,
    value: `${credentials.apiUrl}${granted.pathname}${granted.search}`,
  };
};
