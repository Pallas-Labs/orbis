import type { SetId } from "@orbis/contracts";

import { callOrbis } from "@/lib/orbis";
import type { Credentials } from "@/lib/orbis";

export const getTracklist = async (credentials: Credentials, id: SetId) =>
  await callOrbis(credentials, (client) =>
    client.sets.tracklist({ params: { id } })
  );

export const retryTracklist = async (credentials: Credentials, id: SetId) =>
  await callOrbis(credentials, (client) =>
    client.sets.retryTracklist({ params: { id } })
  );

/** Replaces the Set's Cues with the Host's own lines; Versos never replaces them. */
export const pasteTracklist = async (
  credentials: Credentials,
  id: SetId,
  text: string
) =>
  await callOrbis(credentials, (client) =>
    client.sets.pasteTracklist({ params: { id }, payload: { text } })
  );

/** The Cues a paste would save, without saving them. */
export const previewTracklist = async (
  credentials: Credentials,
  id: SetId,
  text: string
) =>
  await callOrbis(credentials, (client) =>
    client.sets.previewTracklist({ params: { id }, payload: { text } })
  );
