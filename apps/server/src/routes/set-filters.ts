import { TagsPayload } from "@orbis/contracts/http-api";
import { Effect, Schema } from "effect";

interface RawFilters {
  creatorId?: string | null;
  playlistId: string;
  q: string;
  tags: string[];
  source?: string | null;
}

const Tags = TagsPayload.fields.tags;

const Filters = Schema.Struct({
  creatorId: Schema.optionalKey(Schema.String.check(Schema.isMaxLength(100))),
  playlistId: Schema.String.check(Schema.isMaxLength(100)),
  q: Schema.String.check(Schema.isMaxLength(200)),
  source: Schema.optionalKey(
    Schema.Literals(["youtube", "soundcloud", "apple-music"])
  ),
  tags: Tags,
});

const decodeFiltersEffect = Schema.decodeUnknownEffect(Filters);

/** The filters of a request for a list of Sets, as the Library reads them. */
export const readSetFilters = Effect.fn("Sets.readFilters")(
  function* readSetFilters(
    request: { readonly url: string },
    query: {
      readonly autoTag?: readonly string[];
      readonly maxBpm?: number;
      readonly minBpm?: number;
    }
  ) {
    const params = new URL(request.url, "http://localhost").searchParams;

    const rawFilters: RawFilters = {
      playlistId: params.get("playlistId") ?? "",
      q: params.get("q") ?? "",
      tags: params.getAll("tag"),
    };

    if (params.has("creatorId")) {
      rawFilters.creatorId = params.get("creatorId");
    }

    if (params.has("source")) {
      rawFilters.source = params.get("source");
    }

    const filters = yield* decodeFiltersEffect(rawFilters);

    return {
      ...filters,
      ...(query.autoTag !== undefined && { autoTags: [...query.autoTag] }),
      ...(query.maxBpm !== undefined && { maxBpm: query.maxBpm }),
      ...(query.minBpm !== undefined && { minBpm: query.minBpm }),
      tags: [...filters.tags],
    };
  }
);
