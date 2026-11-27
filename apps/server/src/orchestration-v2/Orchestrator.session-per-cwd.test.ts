import { assert, it } from "@effect/vitest";
import { CommandId, MessageId, ProjectId, ThreadId } from "@t3tools/contracts/baseSchemas";
import { ProviderDriverKind, ProviderInstanceId } from "@t3tools/contracts/providerInstance";
import * as IdAllocator from "@t3tools/provider-core/server/IdAllocator";
import type * as ProviderAdapter from "@t3tools/provider-core/server/ProviderAdapter";
import * as Effect from "effect/Effect";
import * as Layer from "effect/Layer";
import * as SqlitePersistence from "../persistence/Sqlite.ts";
import { CodexProviderCapabilities } from "./Adapters/CodexAdapterSupport.ts";
import * as Orchestrator from "./Orchestrator.ts";
import * as ProviderAdapterRegistry from "./ProviderAdapterRegistry.ts";
import * as ProviderReplayHarness from "../../testkit/ProviderReplayHarness.ts";

const instanceId = ProviderInstanceId.make("codex");
const modelSelection = { instanceId, model: "gpt-5.1-codex" };
const adapter = {
  instanceId,
  driver: ProviderDriverKind.make("codex"),
  sharedSessionPerCwd: true,
  getCapabilities: () => Effect.succeed(CodexProviderCapabilities),
  planSelectionTransition: () => Effect.succeed({ type: "apply_on_next_turn" as const }),
  openSession: () => Effect.die("Session ids are decided before any provider process starts"),
} as ProviderAdapter.ProviderAdapter["Service"];
const layerDatabase = SqlitePersistence.layerMemory;
const layerTest = ProviderReplayHarness.layerWithRegistry(
  { name: "session-per-cwd" },
  ProviderAdapterRegistry.layerFromAdapters([adapter]),
  { databaseLayer: layerDatabase, runEffectWorker: false },
).pipe(Layer.provideMerge(layerDatabase));

const startThread = (threadId: ThreadId, worktreePath: string) =>
  Effect.gen(function* () {
    const orchestrator = yield* Orchestrator.OrchestratorV2;
    yield* orchestrator.dispatch({
      type: "thread.create",
      commandId: CommandId.make(`create:${threadId}`),
      threadId,
      projectId: ProjectId.make("project:session-per-cwd"),
      title: threadId,
      modelSelection,
      runtimeMode: "full-access",
      interactionMode: "default",
      branch: null,
      worktreePath,
      createdBy: "user",
      creationSource: "web",
    });
    return yield* send(threadId, "first");
  });

const send = (threadId: ThreadId, text: string) =>
  Effect.gen(function* () {
    const orchestrator = yield* Orchestrator.OrchestratorV2;
    yield* orchestrator.dispatch({
      type: "message.dispatch",
      commandId: CommandId.make(`send:${threadId}:${text}`),
      threadId,
      messageId: MessageId.make(`message:${threadId}:${text}`),
      text,
      attachments: [],
      dispatchMode: { type: "start_immediately" },
      createdBy: "user",
      creationSource: "web",
    });
    const projection = yield* orchestrator.getThreadProjection(threadId);
    return projection.providerThreads.at(-1)!.providerSessionId;
  });

it.layer(layerTest)("per-cwd provider sessions", (it) => {
  it.effect("threads share a provider session only when their cwd is the same", () =>
    Effect.gen(function* () {
      const sessionFor = (cwd: string) =>
        IdAllocator.derive.providerSession({ providerInstanceId: instanceId, cwd });
      const first = yield* startThread(ThreadId.make("thread:cwd-a-1"), "/work/a");
      const second = yield* startThread(ThreadId.make("thread:cwd-a-2"), "/work/a");
      const other = yield* startThread(ThreadId.make("thread:cwd-b"), "/work/b");

      assert.strictEqual(first, sessionFor("/work/a"));
      assert.strictEqual(second, first);
      assert.strictEqual(other, sessionFor("/work/b"));
      assert.notStrictEqual(other, first);
      assert.notStrictEqual(
        first,
        IdAllocator.derive.providerSession({ providerInstanceId: instanceId }),
      );
    }),
  );

  it.effect("a thread moved to another worktree leaves its stored session for the new cwd's", () =>
    Effect.gen(function* () {
      const orchestrator = yield* Orchestrator.OrchestratorV2;
      const threadId = ThreadId.make("thread:cwd-moved");
      const before = yield* startThread(threadId, "/work/moved-from");
      yield* orchestrator.dispatch({
        type: "thread.stop",
        commandId: CommandId.make(`stop:${threadId}`),
        threadId,
      });
      yield* orchestrator.dispatch({
        type: "thread.metadata.update",
        commandId: CommandId.make(`move:${threadId}`),
        threadId,
        worktreePath: "/work/moved-to",
      });
      const after = yield* send(threadId, "second");

      assert.strictEqual(
        before,
        IdAllocator.derive.providerSession({
          providerInstanceId: instanceId,
          cwd: "/work/moved-from",
        }),
      );
      assert.strictEqual(
        after,
        IdAllocator.derive.providerSession({
          providerInstanceId: instanceId,
          cwd: "/work/moved-to",
        }),
      );
    }),
  );
});
