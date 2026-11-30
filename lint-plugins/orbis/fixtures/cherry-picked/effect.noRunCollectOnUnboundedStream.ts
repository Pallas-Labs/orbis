import { Stream } from "effect";

export const all = Stream.runCollect(Stream.repeat(Stream.make(1))); // ✗
