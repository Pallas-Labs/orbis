import type { SignInCodeSchema } from "@orbis/contracts/http-api";

import { callOrbisWithoutKey } from "@/lib/orbis";

/**
 * The two ways a browser without a key signs in (ADR 0020): a Sign-in Code from a
 * device the Person already uses, or joining with the Group Passcode.
 */

export type IssuedSignInCode = typeof SignInCodeSchema.Type;

/** The key's label on the Devices list, such as "Safari on Mac". */
const browserLabel = (userAgent: string): string => {
  const browser =
    [
      ["Edg/", "Edge"],
      ["Firefox/", "Firefox"],
      ["Chrome/", "Chrome"],
      ["Safari/", "Safari"],
    ].find(([marker]) => userAgent.includes(marker ?? ""))?.[1] ?? "Browser";

  const system =
    [
      ["iPhone", "iPhone"],
      ["iPad", "iPad"],
      ["Android", "Android"],
      ["Mac OS X", "Mac"],
      ["Windows", "Windows"],
      ["Linux", "Linux"],
    ].find(([marker]) => userAgent.includes(marker ?? ""))?.[1] ?? null;

  return system === null ? browser : `${browser} on ${system}`;
};

export const redeemSignInCode = async (apiUrl: string, code: string) =>
  await callOrbisWithoutKey(apiUrl, (client) =>
    client.signIn.redeem({
      payload: { code, label: browserLabel(navigator.userAgent) },
    })
  );

export const joinGroup = async (
  apiUrl: string,
  username: string,
  passcode: string
) =>
  await callOrbisWithoutKey(apiUrl, (client) =>
    client.signIn.join({
      payload: { label: browserLabel(navigator.userAgent), passcode, username },
    })
  );
