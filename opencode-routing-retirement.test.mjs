import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { parseJsonc } from "./.agents/skills/delegate/scripts/jsonc.mjs";

const config = parseJsonc(
  readFileSync(new URL("./opencode-global.jsonc", import.meta.url), "utf8"),
);
const routes = config.experimental?.model_routes;

// Oracle: the approved replacement keeps the old route ID, but not its Sol leaf.
test("the compatibility route serves Sonnet and the family defaults stay current", () => {
  assert.equal(config.model, "github-copilot/claude-opus-5.6");
  assert.deepEqual(routes?.sol?.targets, ["github-copilot/claude-sonnet-5.6"]);
  assert.deepEqual(routes?.sonnet?.targets, ["github-copilot/claude-sonnet-5.6"]);
  assert.deepEqual(routes?.opus?.targets, ["github-copilot/claude-opus-5.6"]);
  assert.deepEqual(routes?.haiku?.targets, ["github-copilot/claude-haiku-5.5"]);
  assert.deepEqual(routes?.terra?.targets, ["github-copilot/gpt-6.1-terra"]);
  assert.equal(config.providers?.["github-copilot"]?.models?.["claude-sonnet-5.6"]?.limit?.input, 208192);
  assert.equal(config.providers?.["github-copilot"]?.models?.["claude-opus-5.6"]?.limit?.input, 208192);
});

test("configured route leaves exclude Sol and non-Haiku 5.5", () => {
  assert.ok(routes && Object.keys(routes).length > 0, "routes must exist");
  for (const [name, route] of Object.entries(routes)) {
    for (const target of route.targets ?? []) {
      assert.equal(typeof target, "string", `${name}: expected a model reference`);
      assert.doesNotMatch(target, /(?:^|\/)gpt-[^/#]*sol(?:#|$)/i, `${name}: old Sol leaf`);
      if (!/haiku/i.test(target)) {
        assert.doesNotMatch(target, /5[.-]5(?:[-#]|$)/i, `${name}: old 5.5 leaf`);
      }
    }
  }
});

test("background does not retry the same Sonnet leaf at the same effort", () => {
  assert.deepEqual(routes?.background?.targets, [
    "opencode-route/carbon#medium",
    "opencode-route/sol#high",
  ]);
  const resolve = (target, inherited, seen = new Set()) => {
    const [ref, variant] = target.split("#");
    const effort = variant ?? inherited ?? "default";
    if (!ref.startsWith("opencode-route/")) return [`${ref}#${effort}`];
    const name = ref.slice("opencode-route/".length);
    assert.ok(!seen.has(name), `route cycle at ${name}`);
    const route = routes?.[name];
    assert.ok(route?.targets?.length, `missing route ${name}`);
    const next = new Set(seen).add(name);
    return route.targets.flatMap((leg) => resolve(leg, effort, next));
  };
  const leaves = resolve("opencode-route/background");
  assert.ok(leaves.length > 0, "background must resolve to leaves");
  assert.equal(new Set(leaves).size, leaves.length, `duplicate leaves: ${leaves.join(", ")}`);
});
