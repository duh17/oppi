// A new session with an agent, from Roam's own message box. Our server makes the session with the agent's limits; only then
// does the box hand its message over to it. Refused, the box keeps text and files and says why.

import { Button, Dropdown, Heading, Text } from "@earendil-works/elanor-react";
import { isChordError, obj, str, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { FolderIcon, messageOf, plugin, slotOf, useHost, useLinks, useMessages, usePageSlot, usePopup } from "@earendil-works/pi-roam/v1/web";
import { Composer, type ComposerProps } from "@earendil-works/pi-roam/v1/web/transcript";
import { useEffect, useMemo, useRef, useState } from "react";
import styles from "./agents.module.css";
import type { AgentsProps } from "./agents-view.tsx";
import type { Agent } from "./contract.ts";
import { messages } from "./messages.ts";

const agentsWeb = plugin("oppi.agents");
/** The project a person started it in last, for each agent. */
const LastProject = agentsWeb.pageSlot("last-project", { initial: "", stored: { version: 1, schema: str() } });
/**
 * The key of the session a person wants for `text`, kept until that session is there, for each agent and project: with it
 * the server answers with the one it made. Another text wants another session: the first may be at work by then.
 */
const Wanted = agentsWeb.pageSlot("wanted", { initial: { request: "", text: "" }, stored: { version: 1, schema: obj({ request: str(), text: str() }) } });

/** What the box takes: not the chips below it, our own link to the agents among them. */
const SLOTS = ["controls", "attach", "suggestions"] as const;
/** What `about` holds at most. */
const ABOUT = 2_000;

type NewSessionProps = {
  readonly agent: Agent;
  readonly held: AgentsProps["held"];
  /** The project the address names. */
  readonly project: WorkspaceId | undefined;
  readonly choose: (project: WorkspaceId) => void;
};

export function NewSession({ agent, held, project: named, choose }: NewSessionProps) {
  const { t } = useMessages(messages);
  const host = useHost();
  const links = useLinks();
  const [last] = usePageSlot(LastProject, agent.id);
  const { projects } = agent;
  const project = named === undefined ? (projects.find(({ workspace }) => workspace === last) ?? (projects.length === 1 ? projects[0] : undefined)) : projects.find(({ workspace }) => workspace === named);
  const box = useRef<HTMLElement>(null);
  const [starting, setStarting] = useState(0);
  /** Whether the page still shows: a session opens only for whoever waits for it here. */
  const shows = useRef(false);
  useEffect(() => {
    shows.current = true;
    return () => {
      shows.current = false;
    };
  }, []);
  const send: ComposerProps["send"] = async (parts, _how, context, handOver) => {
    if (project === undefined) throw new Error(t("chooseFirst"));
    setStarting((count) => count + 1);
    try {
      const wanted = slotOf(host, Wanted, `${agent.id}/${project.workspace}`);
      const text = parts.map((part) => (typeof part === "string" ? part : part.label)).join("").trim();
      const kept = wanted.read();
      const request = kept.request !== "" && kept.text === text ? kept.request : crypto.randomUUID();
      wanted.set({ request, text });
      const { session } = await held.can.see!.start({ agent: agent.id, project: project.workspace, request, about: text.slice(0, ABOUT) }, context);
      wanted.remove();
      slotOf(host, LastProject, agent.id).set(project.workspace);
      handOver?.(session);
      if (shows.current) links.open({ kind: "workspace", workspace: session });
    } catch (error) {
      // The server's own words, else Roam's, which for a lost connection are "the link closed".
      throw messageOf(error) === undefined && isChordError(error) && error.code === "unavailable" ? new Error(t("lost")) : error;
    } finally {
      setStarting((count) => count - 1);
    }
  };
  const where = useMemo(() => ({ workspace: project?.workspace ?? projects[0]!.workspace }), [project, projects]);
  return (
    <section ref={box} className={styles.section} data-agent-new="">
      <Heading level={2} size={4}>{t("newSession", agent.name)}</Heading>
      <Composer draft={`oppi.agents/${agent.id}`} where={where} slots={SLOTS} placeholder={t("placeholder", agent.name)} send={send} />
      <div className={styles.below}>
        <ProjectPicker projects={projects} value={project?.workspace ?? null} onPick={choose} />
        {named !== undefined && project === undefined && <Text className={styles.muted} data-agent-elsewhere="">{t("elsewhere", agent.name)}</Text>}
        {starting > 0 && <Text className={styles.muted} role="status">{t("starting", agent.name)}</Text>}
        {/* Roam's notice takes no button, and its box no call to send: this presses Send, and shows while the notice does. */}
        <Button className={styles.again} hierarchy="secondary" onClick={() => box.current?.querySelector<HTMLButtonElement>("[data-composer-send]")?.click()} data-agent-again="">{t("tryAgain")}</Button>
      </div>
    </section>
  );
}

type ProjectPickerProps = { readonly projects: Agent["projects"]; readonly value: WorkspaceId | null; readonly onPick: (project: WorkspaceId) => void };

function ProjectPicker({ projects, value, onPick }: ProjectPickerProps) {
  const { t } = useMessages(messages);
  const popup = usePopup();
  const items = useMemo(() => projects.map(({ workspace, name }) => ({ value: workspace, label: name })), [projects]);
  return (
    <Dropdown.Root<WorkspaceId> items={items} value={value} onValueChange={(chosen) => chosen !== null && onPick(chosen)} open={popup.open} onOpenChange={popup.onOpenChange}>
      <Dropdown.Trigger variant="ghost" aria-label={t("projectIs", items.find((each) => each.value === value)?.label ?? t("chooseProject"))} data-agent-project={value ?? ""}>
        <FolderIcon />
        <Dropdown.Value placeholder={t("chooseProject")} />
        <Dropdown.Icon />
      </Dropdown.Trigger>
      <Dropdown.Portal>
        <Dropdown.Positioner>
          <Dropdown.Popup>
            <Dropdown.List>
              {items.map((each) => (
                <Dropdown.Item key={each.value} value={each.value} data-agent-project-choice={each.label}>
                  <Dropdown.ItemText>{each.label}</Dropdown.ItemText>
                  <Dropdown.ItemIndicator />
                </Dropdown.Item>
              ))}
            </Dropdown.List>
          </Dropdown.Popup>
        </Dropdown.Positioner>
      </Dropdown.Portal>
    </Dropdown.Root>
  );
}
