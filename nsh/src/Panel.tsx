import { computed, signal, Text, View } from "nsh";
import { Command, type CommandRef, Toggle, ToggleGroup } from "nsh/base";
import { currentWindow } from "nsh/desktop";
import { Bench, type Filter, Finder, Launch } from "nanospot-native";

const FILTERS: { id: Filter; label: string }[] = [
  { id: "all", label: "All" },
  { id: "apps", label: "Applications" },
  { id: "files", label: "Files" },
  { id: "folders", label: "Folders" },
];

const BENCH_QUERY = "main";

export function Panel() {
  const window = currentWindow();
  const finder = new Finder(Launch.folder());
  const indexed = signal(false);
  const failure = signal("");
  const query = signal("");
  const filter = signal<Filter>("all");
  let command: CommandRef | undefined;

  const typed = () => query().trim() !== "";
  const hits = computed(() => {
    indexed();
    return finder.search(query(), filter());
  });
  const items = computed(() => hits().map((hit) => ({ id: hit.path, label: hit.name })));
  const count = () => (hits().length === 1 ? "1 result" : `${hits().length} results`);

  async function open(path: string) {
    try {
      await Launch.open(path);
    } catch (error) {
      failure.set(`Could not open: ${String(error)}`);
    }
  }

  async function benchActions(total: number) {
    let printed = 0;
    await Bench.settle();
    for (let done = 0; done < total; done++) {
      if (query() === BENCH_QUERY) {
        query.set("");
        await Bench.settle();
      }
      Bench.start();
      query.set(BENCH_QUERY.slice(0, query().length + 1));
      printed = await Bench.mark();
    }
    Bench.finish(printed);
  }

  async function start() {
    try {
      await finder.index();
      indexed.set(true);
    } catch (error) {
      failure.set(`Could not index your files: ${String(error)}`);
      return;
    }
    const total = Launch.benchActions();
    if (total !== null) await benchActions(total);
    else if (Launch.benchReady()) await Bench.ready();
  }
  void start();

  return (
    <View class="flex-1 bg-background">
      <Command
        ref={(ref) => (command = ref)}
        items={items()}
        filterable={false}
        query={query()}
        onQueryChange={(event) => query.set(event.query)}
        onSelect={(event) => void open(event.id)}
        onCancel={() => window.hide()}
        autoFocus
        placeholder="Nanospot"
        searchAccessibilityLabel="Search"
        accessibilityLabel="Results"
        class="flex-1"
        searchBarClass="flex-row items-center border-b border-border px-5"
        searchClass="h-14 flex-1 text-2xl text-foreground placeholder:text-muted-foreground"
        listClass="flex-1 px-2"
        itemClass="h-12 flex-row items-center rounded-lg px-3 focus:bg-accent"
        renderItem={(entry) => <Text class="text-sm text-foreground">{entry.label}</Text>}
        empty={
          <If when={typed()}>
            <Text class="py-6 text-center text-sm text-muted-foreground">
              {indexed() ? `No results match “${query().trim()}”` : "Indexing your files…"}
            </Text>
          </If>
        }
        footer={
          <If when={typed()}>
            <View class="flex-row items-center gap-3 border-t border-border px-4 py-2">
              <ToggleGroup class="flex-row gap-1">
                <Each of={FILTERS}>
                  {(option) => (
                    <Toggle
                      testID={`filter-${option().id}`}
                      pressed={filter() === option().id}
                      accessibilityLabel={option().label}
                      onChange={() => {
                        filter.set(option().id);
                        command?.focus();
                      }}
                      class="rounded-md px-2 py-1 aria-pressed:bg-accent"
                    >
                      <Text class="text-xs text-foreground">{option().label}</Text>
                    </Toggle>
                  )}
                </Each>
              </ToggleGroup>
              <View class="flex-1" />
              <Text class="text-xs text-muted-foreground">{count()}</Text>
              <Text class="text-xs text-muted-foreground">Open ↵</Text>
            </View>
          </If>
        }
      />
      <If when={failure()}>
        <Text class="px-4 py-2 text-xs text-destructive">{failure()}</Text>
      </If>
    </View>
  );
}
