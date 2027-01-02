import { type App, expect, type OpenOptions, open, test } from "nsh/test";

const TODO = [
  "app-order",
  "app-icons",
  "row-details",
  "all-filters",
  "selection",
  "suggested-apps",
  "completion",
  "link-row",
  "web-rows",
  "query-history",
  "live-index",
  "async-search",
  "hotkeys",
  "presence",
  "panel-size",
  "glass",
  "clipboard-capture",
  "clipboard-board",
  "clipboard-paste",
  "quick-look",
  "disk-access",
  "settings",
];

const DONE: string[] = [];

function parity(id: string, body: () => Promise<void>) {
  DONE.push(id);
  test(id, body);
}

type Stubs = NonNullable<OpenOptions["modules"]>[string];

async function panel(stubs: Stubs = {}): Promise<App> {
  return open("./App.tsx", {
    width: 680,
    height: 500,
    platform: "macos",
    colorScheme: "dark",
    modules: { "nanospot-native": { "Launch.folder": "fixtures/home", ...stubs } },
  });
}

async function search(app: App, query: string, shown: string) {
  await app.type("label:Search", query);
  await app.waitFor(shown);
}

function options(app: App): string[] {
  const names = ["Atlas", "atlas maps", "atlas notes.txt", "keep.txt"];
  return app.texts().filter((text) => names.includes(text));
}

function highlighted(app: App, name: string): boolean {
  return app.viewStyle(`label:${name}`)?.backgroundColor != null;
}

parity("empty-panel", async () => {
  const app = await panel();
  expect(app.shows("label:Search")).toBe(true);
  expect(options(app)).toEqual([]);
  expect(app.shows("id:filter-all")).toBe(false);
});

parity("search-apps-and-files", async () => {
  const app = await panel();
  await search(app, "atlas", "text:atlas notes.txt");
  expect(options(app)[0]).toBe("Atlas");
  expect([...options(app)].sort()).toEqual(["Atlas", "atlas maps", "atlas notes.txt", "keep.txt"]);
  expect(app.texts()).toContain("4 results");
});

parity("filters", async () => {
  const app = await panel();
  await search(app, "atlas", "text:atlas notes.txt");
  await app.press("id:filter-apps");
  expect(options(app)).toEqual(["Atlas"]);
  await app.press("id:filter-folders");
  expect(options(app)).toEqual(["atlas maps"]);
  expect(app.texts()).toContain("1 result");
  await app.press("id:filter-files");
  expect([...options(app)].sort()).toEqual(["atlas notes.txt", "keep.txt"]);
  await app.press("id:filter-all");
  expect(app.texts()).toContain("4 results");
});

parity("arrows", async () => {
  const app = await panel();
  await search(app, "atlas", "text:atlas notes.txt");
  const [first, second] = options(app);
  expect(highlighted(app, first!)).toBe(true);
  await app.keyboard.press("down");
  expect(highlighted(app, first!)).toBe(false);
  expect(highlighted(app, second!)).toBe(true);
  await app.keyboard.press("up");
  expect(highlighted(app, first!)).toBe(true);
});

parity("open", async () => {
  const opened: string[] = [];
  const app = await panel({ "Launch.open": (path: string) => void opened.push(path) });
  await search(app, "notes", "text:atlas notes.txt");
  await app.keyboard.press("enter");
  await app.waitUntil(() => opened.length === 1);
  expect(opened[0]!.endsWith("/fixtures/home/atlas notes.txt")).toBe(true);
  expect(app.shows("text:atlas notes.txt")).toBe(true);
});

parity("no-match", async () => {
  const app = await panel();
  await search(app, "zzqqxx", "text:No results match “zzqqxx”");
  expect(options(app)).toEqual([]);
  expect(app.texts()).toContain("0 results");
});

parity("escape", async () => {
  const app = await panel();
  await search(app, "atlas", "text:atlas notes.txt");
  await app.keyboard.press("escape");
  expect(options(app)).toEqual([]);
  expect(app.value("label:Search")).toBe("");
  expect(app.shows("label:Search")).toBe(true);
  await app.keyboard.press("escape");
  await app.waitFor("label:Search", { state: "gone" });
});

test("bench mode times each action and then finishes", async () => {
  const finished: number[] = [];
  await panel({
    "Launch.benchActions": 7,
    "Bench.finish": (printed: number) => void finished.push(printed),
  });
  const deadline = Date.now() + 10_000;
  while (finished.length === 0 && Date.now() < deadline) await new Promise((resolve) => setTimeout(resolve, 20));
  expect(finished).toEqual([7]);
});

test("parity list", async () => {
  expect(new Set([...DONE, ...TODO]).size).toBe(DONE.length + TODO.length);
  console.log(`parity ${DONE.length} of ${DONE.length + TODO.length}`);
  if (process.env.PARITY_STRICT === "1") expect(TODO).toEqual([]);
});
