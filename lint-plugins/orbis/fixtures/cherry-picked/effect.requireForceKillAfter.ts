import { ChildProcess } from "effect/process";

export const command = ChildProcess.make("ls", ["-l"], {}); // ✗
