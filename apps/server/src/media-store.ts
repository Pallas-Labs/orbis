import { mkdir, readdir, rename, rm, stat } from "node:fs/promises";
import path from "node:path";

import { Context, Effect, Layer, Predicate, Schema } from "effect";

import { audioIndexPath } from "./audio-pieces.js";
import { CommandDidNotRun } from "./command-did-not-run.js";
import { LibraryError } from "./errors.js";
import { outputTail } from "./logging.js";

export interface MediaStoreOptions {
  readonly audioDir?: string;
  readonly ffprobePath?: string;
  readonly ffmpegPath?: string;
}

export interface StoredAudio {
  readonly bytes: number;
  readonly durationSeconds: number;
  readonly format: string;
}

export interface AudioInventory {
  readonly files: readonly (StoredAudio & { readonly setId: string })[];
  /** The Sets with a file that is there but that the node could not read. */
  readonly unread: readonly string[];
}

export interface MediaFile {
  readonly path: string;
  readonly contentType: string;
  readonly bytes: number;
}

// Two gibibytes caps one stored download. Six hours at the richest source bitrate is an
// order of magnitude smaller; anything past the cap is a stuck stream, not a set.
const MAX_AUDIO_BYTES = 2 * 1024 * 1024 * 1024;

const ProbeFormat = Schema.Struct({
  format: Schema.Struct({
    duration: Schema.String,
    format_name: Schema.String,
  }),
});

const ProbeOutput = Schema.fromJsonString(ProbeFormat);
const decodeProbeOutputEffect = Schema.decodeUnknownEffect(ProbeOutput);

const contentTypeFor = (format: string): string | undefined => {
  if (format === "mp3") {
    return "audio/mpeg";
  }

  if (format === "ogg") {
    return "audio/ogg";
  }

  if (format === "m4a") {
    return "audio/mp4";
  }

  return undefined;
};

/** The audio folder could not be read or written. */
const storageFailed = () =>
  new LibraryError({
    message: "Could not complete the library request.",
    statusCode: 500,
  });

/** The system's code for a failed file call, such as `ENOENT`. */
const codeOf = (cause: unknown): string =>
  Predicate.hasProperty(cause, "code") && Predicate.isString(cause.code)
    ? cause.code
    : "unknown";

const downloadFailed = (reason: string) =>
  new LibraryError({ message: reason, statusCode: 500 });

/** Removes one suffix of a Set's audio, which a release or a replacement clears. */
const removeAudioFile = async (
  directory: string,
  id: string,
  suffix: string
): Promise<void> => {
  await rm(path.join(directory, `${id}.${suffix}`), { force: true });
};

/**
 * A command that did not start (126 or 127 from a shell or the loader) or that a signal
 * killed (128 and up through a wrapper). ffprobe exits 1 on a file it refuses.
 */
const FIRST_DID_NOT_RUN_EXIT = 126;

const unreadable = () =>
  downloadFailed("The downloaded audio could not be read.");

/** A remux in progress. The inventory takes no name with a second dot, so it never lists one. */
const REMUX_SUFFIX = "ogg.part";

const storeStep = <A>(step: () => Promise<A>) =>
  Effect.tryPromise({
    catch: () => downloadFailed("The downloaded audio could not be stored."),
    try: step,
  });

export class MediaStore extends Context.Service<
  MediaStore,
  {
    readonly inventory: (
      onlySetId?: string
    ) => Effect.Effect<AudioInventory, LibraryError>;
    readonly fileFor: (id: string, format: string) => string;
    readonly partialPath: (id: string) => string;
    readonly ensureDirectory: Effect.Effect<void, LibraryError>;
    readonly removeFiles: (id: string) => Effect.Effect<void, LibraryError>;
    readonly streamResponse: (
      response: Response,
      destination: string,
      onProgress: (received: number, total: number | null) => void,
      signal: AbortSignal
    ) => Effect.Effect<void, LibraryError>;
    readonly storeDownloaded: (
      setId: string,
      partialPath: string
    ) => Effect.Effect<StoredAudio, LibraryError>;
    readonly readReady: (
      setId: string,
      format: string
    ) => Effect.Effect<MediaFile, LibraryError>;
  }
>()("@orbis/MediaStore") {
  static removeFiles(id: string, options: MediaStoreOptions = {}) {
    const directory = options.audioDir ?? path.join(".", "audio");

    return Effect.tryPromise({
      catch: () =>
        new LibraryError({
          message: "Could not release audio.",
          statusCode: 500,
        }),
      try: async () => {
        // A release clears the three formats a stored Set can have, its analysis and
        // its index, and no more, so the list at the call names every file it removes.
        await Promise.all([
          removeAudioFile(directory, id, "ogg"),
          removeAudioFile(directory, id, "mp3"),
          removeAudioFile(directory, id, "m4a"),
          removeAudioFile(directory, id, "analysis.json"),
          rm(audioIndexPath(directory, id), { force: true }),
        ]);
      },
    });
  }

  static layer(options: MediaStoreOptions = {}): Layer.Layer<MediaStore> {
    const audioDir = options.audioDir ?? path.join(".", "audio");
    const ffprobePath = options.ffprobePath ?? "ffprobe";
    const ffmpegPath = options.ffmpegPath ?? "ffmpeg";

    const fileFor = (id: string, format: string) =>
      path.join(audioDir, `${id}.${format}`);

    const partialPath = (id: string) => path.join(audioDir, `${id}.part`);

    const runCommand = Effect.fn("MediaStore.runCommand")(function* runCommand(
      command: string,
      args: readonly string[]
    ) {
      const ran = yield* Effect.tryPromise({
        catch: (cause) =>
          cause instanceof Error ? cause.message : String(cause),
        try: async (signal) => {
          const proc = Bun.spawn([command, ...args], {
            signal,
            stderr: "pipe",
            stdout: "pipe",
          });

          const [output, stderr, code] = await Promise.all([
            new Response(proc.stdout).text(),
            new Response(proc.stderr).text(),
            proc.exited,
          ]);

          return { code, output, signal: proc.signalCode, stderr };
        },
      }).pipe(
        Effect.tapError((reason) =>
          Effect.logWarning("media command did not start").pipe(
            Effect.annotateLogs({ command: path.basename(command), reason })
          )
        ),
        Effect.mapError(() => new CommandDidNotRun())
      );

      if (ran.code !== 0) {
        yield* Effect.logWarning("media command failed").pipe(
          Effect.annotateLogs({
            command: path.basename(command),
            exitCode: ran.code,
            signal: ran.signal,
            stderr: outputTail(ran.stderr),
          })
        );

        return yield* Effect.fail(
          ran.signal !== null || ran.code >= FIRST_DID_NOT_RUN_EXIT
            ? new CommandDidNotRun()
            : unreadable()
        );
      }

      return ran.output;
    });

    const probe = Effect.fn("MediaStore.probe")(function* probe(
      filePath: string
    ) {
      const output = yield* runCommand(ffprobePath, [
        "-v",
        "error",
        "-show_entries",
        "format=format_name,duration",
        "-of",
        "json",
        filePath,
      ]);

      const probed = yield* decodeProbeOutputEffect(output).pipe(
        Effect.tapError(() =>
          Effect.logWarning("ffprobe output did not parse").pipe(
            Effect.annotateLogs({ output: outputTail(output) })
          )
        ),
        Effect.mapError(unreadable)
      );

      const durationSeconds = Number(probed.format.duration);

      if (!Number.isFinite(durationSeconds)) {
        yield* Effect.logWarning("ffprobe reported no duration").pipe(
          Effect.annotateLogs({ container: probed.format.format_name })
        );

        return yield* Effect.fail(unreadable());
      }

      return {
        container: probed.format.format_name,
        durationSeconds,
      };
    });

    const streamResponse = Effect.fn("MediaStore.streamResponse")(
      function* streamResponse(
        response: Response,
        destination: string,
        onProgress: (received: number, total: number | null) => void,
        signal: AbortSignal
      ) {
        if (!response.body) {
          return yield* Effect.fail(
            downloadFailed("The audio stream ended before it began.")
          );
        }

        const totalHeader = response.headers.get("content-length");

        const total =
          totalHeader === null || totalHeader === ""
            ? null
            : Number(totalHeader);

        const writer = Bun.file(destination).writer();

        // Recurses once per chunk; a traced span per chunk multiplied time and heap about fivefold.
        const drain = Effect.fnUntraced(function* drainChunk(
          reader: ReadableStreamDefaultReader<Uint8Array>,
          received: number
        ): Effect.fn.Return<number, LibraryError> {
          if (signal.aborted) {
            return yield* Effect.fail(
              downloadFailed("The download was canceled.")
            );
          }

          const { done, value } = yield* Effect.tryPromise({
            catch: () =>
              downloadFailed(
                signal.aborted
                  ? "The download was canceled."
                  : "The audio stream broke off."
              ),
            try: async () => await reader.read(),
          });

          if (done) {
            return received;
          }

          const next = received + value.byteLength;

          if (next > MAX_AUDIO_BYTES) {
            return yield* Effect.fail(
              downloadFailed("The audio exceeded the size bound.")
            );
          }

          // A full buffer makes the sink return a promise that settles once it flushes.
          yield* Effect.tryPromise({
            catch: () => downloadFailed("Could not write the audio."),
            try: async () => await writer.write(value),
          });
          onProgress(next, Number.isFinite(total) ? total : null);

          return yield* drain(reader, next);
        });

        const endWriter = Effect.tryPromise({
          catch: () => downloadFailed("Could not write the audio."),
          try: async () => {
            await writer.end();
          },
        });

        yield* drain(response.body.getReader(), 0).pipe(
          // A failed download still closes the file; its own failure is the one reported.
          Effect.onError(() => Effect.ignore(endWriter)),
          // A flush that fails fails the download.
          Effect.andThen(endWriter)
        );
      }
    );

    const storeDownloaded = Effect.fn("MediaStore.storeDownloaded")(
      function* storeDownloaded(setId: string, tmpPath: string) {
        if (Bun.file(tmpPath).size === 0) {
          return yield* Effect.fail(downloadFailed("The download was empty."));
        }

        const { container, durationSeconds } = yield* probe(tmpPath).pipe(
          Effect.mapError(unreadable)
        );

        if (/matroska|webm/u.test(container)) {
          const finalPath = fileFor(setId, "ogg");
          // ffmpeg that stops part way must not leave a cut file in the place of a whole one.
          const remuxPath = fileFor(setId, REMUX_SUFFIX);
          yield* runCommand(ffmpegPath, [
            "-y",
            "-v",
            "error",
            "-i",
            tmpPath,
            "-map",
            "0:a:0",
            "-c:a",
            "copy",
            "-f",
            "ogg",
            remuxPath,
          ]).pipe(
            Effect.mapError(() =>
              downloadFailed("The downloaded audio could not be stored.")
            ),
            Effect.andThen(
              storeStep(async () => {
                await rename(remuxPath, finalPath);
                await rm(tmpPath, { force: true });
              })
            ),
            Effect.ensuring(
              Effect.ignore(
                storeStep(async () => {
                  await rm(remuxPath, { force: true });
                })
              )
            )
          );

          return {
            bytes: Bun.file(finalPath).size,
            durationSeconds,
            format: "ogg",
          } satisfies StoredAudio;
        }

        if (container === "mp3" || container === "ogg") {
          const format = container;
          yield* storeStep(async () => {
            await rename(tmpPath, fileFor(setId, format));
          });

          return {
            bytes: Bun.file(fileFor(setId, format)).size,
            durationSeconds,
            format,
          } satisfies StoredAudio;
        }

        // The stored format follows the source codec; m4a is kept as delivered.
        if (/mp4|m4a/u.test(container)) {
          yield* storeStep(async () => {
            await rename(tmpPath, fileFor(setId, "m4a"));
          });

          return {
            bytes: Bun.file(fileFor(setId, "m4a")).size,
            durationSeconds,
            format: "m4a",
          } satisfies StoredAudio;
        }

        return yield* Effect.fail(
          downloadFailed("The download delivered an unsupported container.")
        );
      }
    );

    const readReady = Effect.fn("MediaStore.readReady")(function* readReady(
      setId: string,
      format: string
    ) {
      const contentType = contentTypeFor(format);

      if (contentType === undefined) {
        return yield* Effect.fail(
          new LibraryError({
            message: "This set has no audio yet.",
            statusCode: 404,
          })
        );
      }

      const filePath = fileFor(setId, format);
      const file = Bun.file(filePath);

      const exists = yield* Effect.tryPromise({
        catch: storageFailed,
        try: async () => await file.exists(),
      });

      if (!exists) {
        return yield* Effect.fail(
          new LibraryError({
            message: "This set has no audio yet.",
            statusCode: 404,
          })
        );
      }

      return {
        bytes: file.size,
        contentType,
        path: filePath,
      } satisfies MediaFile;
    });

    const removeFiles = Effect.fn("MediaStore.removeFiles")((id: string) =>
      Effect.tryPromise({
        catch: storageFailed,
        try: async () =>
          // A stored Set has at most a partial pair, a remux, the three audio formats, its
          // analysis and its index, so the list at the call names every file it removes.
          await Promise.all([
            removeAudioFile(audioDir, id, "part"),
            removeAudioFile(audioDir, id, "part.ytdl"),
            removeAudioFile(audioDir, id, REMUX_SUFFIX),
            removeAudioFile(audioDir, id, "ogg"),
            removeAudioFile(audioDir, id, "mp3"),
            removeAudioFile(audioDir, id, "m4a"),
            removeAudioFile(audioDir, id, "analysis.json"),
            rm(audioIndexPath(audioDir, id), { force: true }),
          ]),
      }).pipe(Effect.asVoid)
    );

    /**
     * Each reconnect sends the full inventory before the Group takes work, and
     * probing every file again took seconds, so a file keeps its result while
     * its size and modification time are unchanged.
     */
    const probed = new Map<
      string,
      {
        readonly bytes: number;
        readonly durationSeconds: number;
        readonly modifiedMs: number;
      }
    >();

    const inventory = Effect.fn("MediaStore.inventory")(function* inventory(
      onlySetId?: string
    ) {
      const names = yield* Effect.tryPromise({
        catch: storageFailed,
        try: async () => await readdir(audioDir),
      });

      const present = new Set(names);

      for (const name of probed.keys()) {
        if (!present.has(name)) {
          probed.delete(name);
        }
      }

      const files: (StoredAudio & { readonly setId: string })[] = [];
      const unread = new Set<string>();

      for (const name of names) {
        const match = /^(?<id>[a-zA-Z0-9_-]+)\.(?<format>mp3|ogg|m4a)$/u.exec(
          name
        );

        if (!match?.groups) {
          continue;
        }

        const { id: setId, format } = match.groups;

        if (
          setId === undefined ||
          setId === "" ||
          format === undefined ||
          format === "" ||
          (onlySetId !== undefined && onlySetId !== "" && onlySetId !== setId)
        ) {
          continue;
        }

        const filePath = fileFor(setId, format);

        const stats = yield* Effect.tryPromise({
          catch: codeOf,
          try: async () => await stat(filePath),
        }).pipe(Effect.result);

        if (stats._tag === "Failure") {
          // A file removed since the folder was read is gone; any other file is still there.
          if (stats.failure !== "ENOENT") {
            unread.add(setId);
            yield* Effect.logWarning("stored audio could not be read").pipe(
              Effect.annotateLogs({ reason: stats.failure, set: setId })
            );
          }

          continue;
        }

        const { mtimeMs: modifiedMs, size: bytes } = stats.success;
        const known = probed.get(name);

        if (known?.bytes === bytes && known.modifiedMs === modifiedMs) {
          files.push({
            bytes,
            durationSeconds: known.durationSeconds,
            format,
            setId,
          });
          continue;
        }

        const metadata = yield* probe(filePath).pipe(
          Effect.catchTag("LibraryError", () => Effect.succeed(null)),
          // The next file would fail the same way, and a short list reads as lost audio.
          Effect.mapError(storageFailed)
        );

        if (metadata === null) {
          unread.add(setId);
          continue;
        }

        const { durationSeconds } = metadata;
        probed.set(name, { bytes, durationSeconds, modifiedMs });
        files.push({ bytes, durationSeconds, format, setId });
      }

      return { files, unread: [...unread] };
    });

    const ensureDirectory = Effect.gen(function* ensureDirectory() {
      const names = yield* Effect.tryPromise({
        catch: storageFailed,
        try: async () => {
          await mkdir(audioDir, { recursive: true });

          return await readdir(audioDir);
        },
      });

      // Nothing runs yet, so a remux here is one that a stopped process left.
      yield* Effect.forEach(
        names.filter((name) => name.endsWith(`.${REMUX_SUFFIX}`)),
        (name) =>
          Effect.tryPromise({
            catch: storageFailed,
            try: async () => {
              await rm(path.join(audioDir, name), { force: true });
            },
          }),
        { concurrency: 4, discard: true }
      );
    }).pipe(Effect.withSpan("MediaStore.ensureDirectory"));

    return Layer.succeed(
      MediaStore,
      MediaStore.of({
        ensureDirectory,
        fileFor,
        inventory,
        partialPath,
        readReady,
        removeFiles,
        storeDownloaded,
        streamResponse,
      })
    );
  }
}
