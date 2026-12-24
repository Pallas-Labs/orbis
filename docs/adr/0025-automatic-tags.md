# Tag every Set automatically, by evidence and from one vocabulary

Nobody should have to organize the Library by hand, so Orbis gives each Set its own Automatic Tags in the background. They live beside a Person's Tags and never touch them.

**One vocabulary.** A tag has one id, one facet and any number of aliases. A run reuses a known name before it adds one, and joining two names, or renaming one, fixes every Set that carries it. The migration seeds the vocabulary; it is a start, not a limit.

**A tag has to sort (PAL-4582).** A name made only of words that fit nearly every Set, such as "mix", "DJ set" or "electronic music", is never a tag. `BROAD_NAME` in `auto-tag-rules.ts` is the one rule. An artist's name is free of it. The name can still be an alias of a tag that sorts, and an alias that is split off is then forgotten rather than made a tag. So the kinds are live act, radio show and album, and a Set without a kind is a DJ set or a mix.

**Evidence decides, not a model.** A run proposes tags, and the service counts the signs it can check: the name is in the Set's own title or channel, two or more sources agree on the artist, other Sets carry the tag, similar Sets carry it. `APPLY_SCORE` in `auto-tag-evidence.ts` is the one threshold. Below it a tag is only suggested. Another Set counts only where the tag stands on something other than a model: the Set's own text names it, a checked fact about its artist gives it, or the Host accepted it. Otherwise a guess made on a few similar Sets would confirm itself, and so would a tag that such a Set passed on. A measured tempo can count against a sound and never for one. What a series books says nothing about one Set's sound. What an artist is known for is only suggested when the run read the Set and did not name it: on a trial of 150 Sets, half the sounds that artists passed on were ones the model had left out.

Two kinds of tag need more than that. A city or a country is a fact about an artist or an event, so similar Sets never count for it. `auto_tag_names.place` marks the seeded ones, and any scene a run adds, since nobody has said it is not one. A series that only the channel names can be just an uploader, so it stays suggested. A title that names it, the seed, or the Host's word on any Set settles it.

Every tag of every Set is weighed again when evidence changes: a run's answer, a decision, a fact or a tag's names. So the order of the Sets does not matter, and a decision works both ways. Two Sets where the Host accepts a tag can apply it to similar ones, and taking one back makes those suggestions again. What the Host decided on a Set never moves.

**Facts are kept and checked.** `auto_tag_facts` holds what Orbis knows about each artist and series: the tags they are known for, their other spellings, and the namesakes they are not. A fact is `host`, `researched` or `unverified`, with its links and the date it was checked. Only the first two support an applied tag. The Host confirms, corrects or refuses a fact, and no run changes that; a refused fact stays as wrong, so research does not bring it back.

**A confirmed fact keeps to the Sets where it is heard.** An artist plays more sounds than one Set holds. So when the Host confirms a fact that Orbis had, the tag applies where the run named it and is suggested on the artist's other Sets. A fact the Host adds or corrects applies to all of them, because the model may know only a namesake. The Host can ask for either (`reach`). A read lays the Host's facts over a Set, so one answer reaches every Set of the artist at once.

**The Host's decision on one Set is kept apart.** Runs write `set_auto_tags`, and the Host writes `set_auto_tag_decisions`.

**Playlists stay private.** What a Person's Playlists teach is asked for in a separate call and stored for that Person alone. The proposer may be another company's model, so only the Host's Playlists are read, until each Person can turn it on. Nothing from a Playlist reaches the shared vocabulary, another Person or a log.

That call uses only names the vocabulary has, and its answer needs a second sign too. It applies when the shared run of the Set named the tag as well, or when two other Sets of one of that Person's Playlists carry it on shared evidence. A place never applies this way. Anything else is suggested. A Playlist whose whole name is a sound, a vibe or a scene of the vocabulary is that Person's own word, so its Sets have the tag for them with no second sign, a place too, unless it was refused on the Set. Each read works this out, so it follows the Playlists as they change.

**The proposer is one service.** `TagProposer` answers for one Set. Its answer is untrusted: it is held to a schema, must repeat the Set's id and title, and is refused when it names another Set. A model answers when `ORBIS_TAG_MODEL` names one and its key is set; without them nothing is tagged.

A run is a leased job in `set_jobs`. The service tries three times, a read starts a lost run again, and the Host can ask for one at any time.

**When tags are worked out (PAL-4578).** A Tracklist is evidence, so the tags wait while Versos is being asked about a Set, and a normal save costs one run. A Set that nobody is asking about, such as one that waits for its turn, is tagged at once with what is known. When a Tracklist arrives later, or the Host pastes one, its songs make the tags due once more. The same songs again change nothing. What the Host or a Person decided stays, as after every run.

**When the details could not be read (PAL-4642).** A Set's description, source tags and chapters are evidence too. When their read fails, the service reads them again by itself (`details-reads.ts`): one Set at a time, at most one every 5 minutes, the Set somebody played last first. A Set gets six such reads, with the same growing waits as a failed Tracklist ask, and then the service stops. A read that found no audio node connected uses up none of the six. A read for a save goes first. When the details arrive they fill what is empty, and the tags are due once more: one run, and one more for the Host's Playlists. The clean title is due again only if the read brought a creator that the Set lacked, because the title is read from nothing else.

Rejected alternatives:

- **Use a Person's Tags.** A run would then overwrite what somebody typed, and every Person would need their own run.
- **Trust the model's confidence.** It is high for wrong answers too.
- **Let the Host's decisions edit the run's rows.** The next run would replace them.
