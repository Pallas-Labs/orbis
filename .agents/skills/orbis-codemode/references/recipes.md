# Orbis Code Mode recipes

Each recipe is one `execute` program. A program may call several namespaces in one run.

## Sets that cannot play

```js
const { sets: library } = await sets.list();
return library
  .filter((set) => set.downloadState === "failed" || set.downloadState === "canceled")
  .map((set) => ({ id: set.id, state: set.downloadState, title: set.title }));
```

## Add a tag to every Set with another tag

`curate.setTags` replaces a Set's tags, so keep the tags it has. `sets.list` also takes `q`, words in the title or creator.

```js
const { sets: found } = await sets.list({ tag: ["techno"] });
const changed = [];
for (const set of found) {
  if (set.tags.includes("dance")) continue;
  await curate.setTags({ id: set.id, tags: [...set.tags, "dance"] });
  changed.push(set.title);
}
return changed;
```

## A Playlist from Heavy Rotation

```js
const { sets: heard } = await library.heavyRotation({ range: "quarter" });
const playlist = await curate.createPlaylist({ name: "Quarter in rotation" });
const { sets: placed } = await curate.setPlaylistSets({
  id: playlist.id,
  setIds: heard.slice(0, 20).map((set) => set.id),
});
return { name: playlist.name, sets: placed.length };
```
