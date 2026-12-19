import * as stylex from "@stylexjs/stylex";
import { Link, createFileRoute } from "@tanstack/react-router";

import { RouteProblem } from "@/components/route-problem";
import { SetPageV2 } from "@/components/set-page/set-page-v2";
import { flags } from "@/flags.gen";
import { listSets, readSet } from "@/lib/library";
import { FAILURE_MESSAGES } from "@/lib/orbis";
import { listPlaylists } from "@/lib/playlists";
import { getTracklist } from "@/lib/tracklists";
import type { Session } from "@/routes/_app";
import { layout } from "@/styles/layout";
import { colors } from "@/styles/tokens.stylex";
import { type } from "@/styles/type";

const styles = stylex.create({
  back: { color: colors.primary, textDecorationLine: "underline" },
});

const SetNotFound = () => (
  <main {...stylex.props(layout.main)}>
    <h1 {...stylex.props(type.title)}>Set not found</h1>
    <Link {...stylex.props(styles.back, layout.focusOutline)} to="/">
      Back to Library
    </Link>
  </main>
);

const loadSet = async (session: Session, id: string) => {
  const sets = await listSets(session, {});

  if (!sets.ok) {
    throw new Error(FAILURE_MESSAGES[sets.failure]);
  }

  const set = sets.value.sets.find((saved) => saved.id === id) ?? null;

  if (set === null) {
    return null;
  }

  const [tracklist, read, playlists] = await Promise.all([
    getTracklist(session, set.id),
    readSet(session, set.id),
    listPlaylists(session),
  ]);

  return {
    analysis: read.ok ? read.value.analysis : null,
    playlists: playlists.ok ? playlists.value.playlists : [],
    set,
    sets: sets.value.sets,
    tracklist,
  };
};

const SetRoute = ({
  data,
  session,
}: {
  readonly data: Awaited<ReturnType<typeof loadSet>>;
  readonly session: Session;
}) => {
  if (data === null) {
    return <SetNotFound />;
  }

  return (
    <SetPageV2
      analysis={data.analysis}
      canPaste={flags.webPasteTracklist() && session.person.host}
      credentials={session}
      playlists={data.playlists}
      set={data.set}
      sets={data.sets}
      tracklist={data.tracklist}
    />
  );
};

export const Route = createFileRoute("/_app/sets/$id")({
  component: () => (
    <SetRoute
      data={Route.useLoaderData()}
      session={Route.useRouteContext().session}
    />
  ),
  errorComponent: RouteProblem,
  loader: async ({ context, params }) =>
    await loadSet(context.session, params.id),
});
