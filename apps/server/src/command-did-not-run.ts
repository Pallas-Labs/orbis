import { Data } from "effect";

/** ffprobe or ffmpeg did not start, or was killed, so its result says nothing about the file. */
export class CommandDidNotRun extends Data.TaggedError("CommandDidNotRun") {}
