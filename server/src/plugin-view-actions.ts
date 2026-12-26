import type {
  ScreenConfirm,
  ScreenItemAction,
  ScreenItemRow,
  ScreenMenuAction,
  ScreenMenuEntry,
  ScreenOrder,
  ScreenPage,
  ScreenValue,
} from "./shared/types/screens.js";
import type { View, ViewAction, ViewMenuEntry, ViewPage, ViewRow } from "./plugin-views.js";

/**
 * What a view's page claims and lends (`plugin-views.ts`): the titles, symbols, roles,
 * confirmations and pending states its buttons, items and menus take from the view's actions,
 * and how an `act` finds what it runs with on the page the app holds: the entry a row or a
 * section offers (`chosen`), and Edit's order (`orderProblem`).
 */

/**
 * `page` as the host sends it: each action button, and each item's button and swipe action, with
 * what it leaves to its action, and `pending` while `running` says its run (a button's action, an
 * item's `itemRun`) runs.
 */
export function viewPageLent(
  page: ViewPage,
  view: View,
  running: (run: string) => boolean = () => false,
): ScreenPage {
  const lend = <B extends { title?: string; role?: "destructive"; confirm?: ScreenConfirm }>(
    button: B,
    name: string,
    run: string,
  ): B => {
    const action = actionOf(view, name);
    if (!action) return button;
    const pending = running(run) && action.pending !== undefined;
    return {
      ...button,
      title: pending ? action.pending : (button.title ?? action.title),
      ...(button.role === undefined && action.role ? { role: action.role } : {}),
      ...(button.confirm === undefined && action.confirm ? { confirm: action.confirm } : {}),
      ...(pending ? { disabled: true } : {}),
    };
  };
  /** An item's or a menu's action entry, its symbol lent too, running as `run(id)` says. */
  const lendAction = <A extends { id: string; symbol?: string; title?: string }>(
    action: A,
    run: (id: string) => string,
  ): A => {
    const symbol = action.symbol ?? actionOf(view, action.id)?.symbol;
    return lend(symbol === undefined ? action : { ...action, symbol }, action.id, run(action.id));
  };
  const lendMenu = (entries: ViewMenuEntry[], run: (id: string) => string): ViewMenuEntry[] =>
    entries.map((entry) => {
      if ("children" in entry) return { ...entry, children: lendMenu(entry.children, run) };
      if (!("id" in entry)) return entry;
      // A menu's values come only from its page, on every page of the view (`ViewAction.entry`).
      if (actionOf(view, entry.id)?.entry !== true)
        throw new Error(
          `A menu names ${JSON.stringify(entry.id)}: declare that action entry: true`,
        );
      return lendAction(entry, run);
    });
  // An entry's action runs only for an item or a heading (`ViewAction.entry`): a button, switch,
  // choice, bar item or submit naming one would be refused at every tap.
  const notEntry = (name: string | undefined, by: string): void => {
    if (name !== undefined && actionOf(view, name)?.entry === true)
      throw new Error(
        `${by} names ${JSON.stringify(name)}: an entry: true action runs only from an item or a menu`,
      );
  };
  const decorate = (row: ViewRow): ViewRow => {
    if (row.kind === "button") {
      notEntry(row.action, `Button ${JSON.stringify(row.id)}`);
      return row.action === undefined ? row : lend(row, row.action, row.action);
    }
    if (row.kind === "toggle" || row.kind === "choice")
      notEntry(row.action, `Row ${JSON.stringify(row.id)}`);
    if (row.kind === "counts")
      return {
        ...row,
        counts: row.counts.map((count) =>
          count.rows
            ? { ...count, rows: count.rows.map((item) => decorate(item) as typeof item) }
            : count,
        ),
      };
    if (row.kind !== "item") return row;
    const run = (id: string): string => itemRun(id, row.id);
    return {
      ...row,
      ...(row.action ? { action: lendAction(row.action, run) } : {}),
      ...(row.actions ? { actions: row.actions.map((action) => lendAction(action, run)) } : {}),
      ...(row.menu ? { menu: lendMenu(row.menu, run) } : {}),
      ...(row.detail ? { detail: row.detail.map(decorate) } : {}),
    };
  };
  for (const item of page.bar ?? []) notEntry(item.action, `Bar item ${JSON.stringify(item.id)}`);
  notEntry(page.submit?.action, "Submit");
  return {
    ...page,
    sections: page.sections.map((section) => ({
      ...section,
      rows: section.rows.map(decorate),
      ...(section.menu ? { menu: lendMenu(section.menu, (id) => sectionRun(id, section.id)) } : {}),
    })),
  } as ScreenPage;
}

/** The item rows on `page`, those inside other rows included. */
export function itemRows(page: ScreenPage | undefined): ScreenItemRow[] {
  return (page?.sections ?? [])
    .flatMap((section) => section.rows)
    .flatMap((row) =>
      row.kind === "item"
        ? [row, ...(row.detail ?? [])]
        : row.kind === "counts"
          ? row.counts.flatMap(({ rows }) => rows ?? [])
          : [],
    )
    .filter((row): row is ScreenItemRow => row.kind === "item");
}

/** An item's button and swipe actions. */
export function actionsOf(item: ScreenItemRow): ScreenItemAction[] {
  return [...(item.action ? [item.action] : []), ...(item.actions ?? [])];
}

/** A menu's action entries, its submenus' included. */
export function menuActions(menu: readonly ScreenMenuEntry[] | undefined): ScreenMenuAction[] {
  return (menu ?? []).flatMap((entry) =>
    "children" in entry ? menuActions(entry.children) : "id" in entry ? [entry] : [],
  );
}

/**
 * The entry an act chose among a row's or a section's entries of one action: the one whose values
 * are exactly what the app sent; else, unless a menu offers the action too (a stale or forged
 * choice among its entries), the row's button or swipe action of that id (one set of values per
 * row, whatever the app sent); else, without values, the menu's entries when they all carry one
 * set. The values always come from the page, never from the app.
 */
export function chosen(
  buttons: readonly ScreenItemAction[],
  menu: readonly ScreenItemAction[],
  sent: readonly ScreenValue[] | undefined,
): ScreenItemAction | undefined {
  const key = (values: Readonly<Record<string, string | boolean>> | undefined): string =>
    JSON.stringify(Object.entries(values ?? {}).sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)));
  if (sent !== undefined) {
    const wanted = key(Object.fromEntries(sent.map(({ field, value }) => [field, value])));
    const match = [...buttons, ...menu].find((entry) => key(entry.values) === wanted);
    if (match) return match;
    if (menu.length > 0) return undefined;
  }
  if (buttons.length > 0) return buttons[0];
  if (sent !== undefined) return undefined;
  return new Set(menu.map((entry) => key(entry.values))).size === 1 ? menu[0] : undefined;
}

/**
 * Why Edit's `order` does not fit `page`, or undefined: each section listed once and reorderable on
 * it, each item listed once and an item of a reorderable section on it.
 */
export function orderProblem(page: ScreenPage, order: readonly ScreenOrder[]): string | undefined {
  const movable = page.sections.filter((section) => section.reorderable === true);
  const sections = new Set(movable.map((section) => section.id));
  const items = new Set(movable.flatMap((section) => section.rows.map((row) => row.id)));
  const listed = new Set<string>();
  const moved = new Set<string>();
  for (const { section, items: ids } of order) {
    if (!sections.has(section)) return `Section ${section} is not one Edit moves on this page.`;
    if (listed.has(section)) return `The order lists section ${section} twice.`;
    listed.add(section);
    for (const id of ids) {
      if (!items.has(id)) return `Item ${id} is not on this page; it may have changed.`;
      if (moved.has(id)) return `The order lists item ${id} twice.`;
      moved.add(id);
    }
  }
  return undefined;
}

/**
 * An item's run of `action`: `running` keys it by the row, a button's by the action alone. A row's
 * button and its swipe action of one id are one run.
 */
export const itemRun = (action: string, row: string): string => `${action}\u0000${row}`;
/** A header menu's run of `action` for its section, apart from any row's. */
export const sectionRun = (action: string, section: string): string =>
  `${action}\u0000\u0001${section}`;

/** The view's own action `name`, never one its actions object inherits. */
export function actionOf(view: View, name: string): ViewAction<unknown> | undefined {
  const actions = view.actions;
  return actions && Object.hasOwn(actions, name) ? actions[name] : undefined;
}
