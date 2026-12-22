// Playing the Sets a list shows, over HTTP with a real database.
//
// Ways it could fail:
// - The queue takes another order than the list, or a Set that cannot play.
// - A Set named twice, or one that left the Library, fails the whole request.
// - An empty list clears the queue of a Set that is playing.
import { expect, test } from "bun:test";

import { request, transcript } from "./test-http.js";
import { play, queueOf, ready, withSeededApp } from "./test-library.js";

test("transcript: a list of Sets becomes the queue", async () => {
  await withSeededApp(
    [...ready(["a", "b", "c", "d"]), { downloadState: "none", id: "silent" }],
    async (app) => {
      const t = transcript();

      const playing = async () => {
        const queue = await queueOf(app);

        return `${queue.entries.map((set) => set.id).join(" ")}, active ${queue.activeSetId}`;
      };

      const list = async (payload: {
        order?: "listed" | "shuffled";
        setIds: string[];
      }) => {
        const response = await request(app, {
          method: "PUT",
          payload,
          url: "/queue/sets",
        });

        return `${response.statusCode} ${await playing()}`;
      };

      await play(app, "a");
      t.step("play a", await playing());
      t.step("an empty list", await list({ setIds: [] }));
      t.step(
        "501 Sets",
        await list({ setIds: Array.from({ length: 501 }, () => "b") })
      );
      t.step("d, b, c", await list({ setIds: ["d", "b", "c"] }));
      t.step(
        "c, a Set with no audio, one that is gone, c again, a",
        await list({ setIds: ["c", "silent", "gone", "c", "a"] })
      );

      expect(t.text()).toMatchInlineSnapshot(`
        "
        play a  -> a, active a
        an empty list  -> 400 a, active a
        501 Sets  -> 400 a, active a
        d, b, c  -> 200 d b c, active d
        c, a Set with no audio, one that is gone, c again, a  -> 200 c a, active c
        "
      `);

      await list({ order: "shuffled", setIds: ["a", "b", "c", "d"] });
      const shuffled = await queueOf(app);
      const ids = shuffled.entries.map((set): string => set.id);
      expect(ids).toHaveLength(4);
      expect(new Set(ids)).toEqual(new Set(["a", "b", "c", "d"]));
      expect(String(shuffled.activeSetId)).toBe(ids[0] ?? "");
    }
  );
});
