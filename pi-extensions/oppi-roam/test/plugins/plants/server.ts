import { defineFacet, editor, int, method, obj, participant, plugin, str, untilAborted, viewer } from "@earendil-works/pi-roam/v1";
import { serveRequestTypes, thingServer, workspaceServer } from "@earendil-works/pi-roam/v1/server";

const plants = plugin("acme.plants");
const messages = plants.messages({ en: { read: "Read" } });
const Plant = plants.thing("house-plant", {
  version: 1,
  make: { atLeast: editor },
  state: { leaves: int() },
  // Never answers while someone waits.
  methods: { grow: method(obj({}), str()) },
  ticks: { read: { label: messages.message("read"), gives: ["leaves", "grow"], atLeast: viewer } },
});
const Leaves = plants.thingValue(Plant, "leaves", { version: 1, schema: int(), empty: 7 });
const Garden = plants.workspace("garden", { leaf: false, make: { atLeast: editor }, input: obj({}) });

/** A request only its own page could answer. */
const Water = plants.request("water", {
  version: 1,
  input: obj({ question: str() }),
  answer: obj({ litres: int(), when: str() }),
  answeredBy: { atLeast: participant },
  describe: ({ question }) => `Water: ${question}`,
});

export default defineFacet((host, self) => {
  serveRequestTypes(self, [Water]);
  thingServer(host, Plant, {
    values: [Leaves],
    implement: ({ thing, self }) => {
      const leaves = Leaves.at(self, thing);
      return { leaves: () => leaves.value, grow: (_args, ctx) => untilAborted(ctx).then(() => "") };
    },
  });
  workspaceServer(host, Garden, {});
});
