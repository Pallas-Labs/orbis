import { DurableObject } from "cloudflare:workers";

import type { GroupCore } from "./group-core.js";
import type { Environment } from "./index.js";

/**
 * The Group's Durable Object class. The Worker that forwards `/api` requests
 * loads this module too, so it holds no application code: the object loads
 * `group-core.ts` when it starts, and a Worker that only forwards never does
 * (PAL-3527).
 */
export class Group extends DurableObject<Environment> {
  private core: GroupCore | undefined;
  constructor(ctx: DurableObjectState, env: Environment) {
    super(ctx, env);
    // Answered without waking the Group; the node reconnects when a ping goes unanswered.
    ctx.setWebSocketAutoResponse(
      new WebSocketRequestResponsePair("ping", "pong")
    );
    // The gate holds every event until the core has started. The import starts
    // inside it: workerd never settles an `import()` that the constructor
    // starts and its gate then awaits. A failed start resets the object.
    void ctx.blockConcurrencyWhile(async () => {
      const loaded = await import("./group-core.js");
      const core = new loaded.GroupCore(ctx, env);
      await core.start();
      this.core = core;
    });
  }

  private started(): GroupCore {
    if (this.core === undefined) {
      throw new Error("The Group has not started.");
    }

    return this.core;
  }

  override async webSocketMessage(
    socket: WebSocket,
    message: string | ArrayBuffer
  ): Promise<void> {
    await this.started().webSocketMessage(socket, message);
  }

  override webSocketClose(
    socket: WebSocket,
    code: number,
    reason: string
  ): void {
    this.started().webSocketClose(socket, code, reason);
  }

  override webSocketError(socket: WebSocket): void {
    this.started().webSocketError(socket);
  }

  override async alarm(): Promise<void> {
    await this.started().alarm();
  }

  override async fetch(request: Request): Promise<Response> {
    return await this.started().fetch(request);
  }
}
