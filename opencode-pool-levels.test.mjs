import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { parseJsonc } from "./.agents/skills/delegate/scripts/jsonc.mjs";

const config = parseJsonc(
  readFileSync(new URL("./opencode-global.jsonc", import.meta.url), "utf8"),
);

// Oracle: the seven approved machine pools must accept the canonical caller
// labels, including D1's default medium, without changing their leaf pins.
for (const name of [
  "small",
  "speed",
  "scout",
  "workhorse",
  "specialist",
  "summit",
  "background",
]) {
  test(`${name} offers canonical caller levels while retaining pinned targets`, () => {
    const route = config.experimental?.model_routes?.[name];
    assert.ok(route, `${name}: route must exist`);
    assert.ok(
      Array.isArray(route.targets) && route.targets.length > 0,
      `${name}: nonempty target premise`,
    );
    assert.ok(
      route.targets.every(
        (target) => typeof target === "string" && /^[^#]+#[^#]+$/.test(target),
      ),
      `${name}: each target keeps an explicit effort pin`,
    );
    assert.deepEqual(route.levels, ["low", "medium", "high"]);
  });
}
