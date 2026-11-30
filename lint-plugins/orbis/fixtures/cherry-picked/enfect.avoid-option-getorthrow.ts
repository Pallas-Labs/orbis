import { Option } from "effect";

export const first = Option.getOrThrow(Option.some(1)); // ✗
