import {
  ChevronDown,
  ChevronUp,
  Edit3,
  Folder,
  FolderOpen,
  MoreHorizontal,
  Play,
  Plug,
  PlugZap,
  Plus,
  RefreshCw,
  Save,
  Search,
  Server,
  ShieldCheck,
  Terminal,
  Trash2,
  X,
} from "lucide-react";
import { memo, useEffect, useMemo, useRef, useState  } from "react";
import {
  createColumnHelper,
  useTable,
  type RowSelectionState,
  type SortingState,
} from "@tanstack/react-table";
import { useI18n } from "../i18n";
import type { ConnectionStatus, HostGroup, HostProfile, ProxyProfile } from "../types";
import { Badge } from "./ui/badge";
import { Button } from "./ui/button";
import { Card } from "./ui/card";
import { ContextMenu } from "./ui/context-menu";
import { ColumnVisibilityMenu, DataTable, dataTableFeatures, selectColumn } from "./ui/data-table";
import { ConfirmDialog } from "./ui/dialog";
import { IconButton } from "./ui/icon-button";
import HostPolicyLine from "./HostPolicyLine";
import { Input } from "./ui/input";
import { EmptyState, InlineAlert } from "./ui/state";
import { cn } from "../lib/utils";

export type HostConnectionProgress = {
  host: string;
  message: string;
  percent: number;
  busy: boolean;
};

type Props = {
  hosts: HostProfile[];
  groups: HostGroup[];
  proxies: ProxyProfile[];
  selectedHost: string;
  selectedGroup: string;
  connectionStatuses: ConnectionStatus[];
  onSelect: (name: string) => void;
  onGroupSelect: (id: string) => void;
  onCreateGroup: (name: string) => void | Promise<void>;
  onRenameGroup: (id: string, name: string) => void | Promise<void>;
  onDeleteGroup: (id: string) => void | Promise<void>;
  onEdit: (host: HostProfile) => void;
  onOpenAddHost: () => void;
  /** Open this host in the terminal module. */
  onOpenTerminal?: (hostName: string) => void;
  /** Open this host on the single-host execute workbench. */
  onOpenExecute?: (hostName: string) => void;
  /** Open this host in the SFTP / files module. */
  onOpenFiles?: (hostName: string) => void;
  /** In-flight (or just-finished) SSH connect. Only the matching row renders it. */
  connectionProgress?: HostConnectionProgress | null;
  /** Host just saved. The row is highlighted and scrolled into view. */
  highlightHost?: string | null;
  onRemove: (name: string) => void;
  onBatchRemove: (names: string[]) => void;
  onRefresh: () => void;
  onConnect: (name: string) => void;
  onDisconnect: (name: string) => void;
  /** G13: pull trust in from the system OpenSSH `~/.ssh/known_hosts`. */
  onImportOpensshTrust: () => void;
  /** G13: drop this host's keys from the system OpenSSH `~/.ssh/known_hosts`. */
  onForgetOpenssh: (host: HostProfile) => void;
  /** Open the Netcatty vault-backup importer. */
  onImportNetcatty: () => void;
};

/** Group id that lists every host, ignoring `host.group`. */
export const ALL_GROUPS_ID = "__all__";

type ConnState = { connected: boolean; dotClass: string; label: string };

type Row = {
  host: HostProfile;
  connected: boolean;
  connState: ConnState;
  address: string;
};

const columnHelper = createColumnHelper<typeof dataTableFeatures, Row>();

function HostList({
  hosts,
  groups,
  proxies,
  selectedHost,
  selectedGroup,
  connectionStatuses,
  onSelect,
  onGroupSelect,
  onCreateGroup,
  onRenameGroup,
  onDeleteGroup,
  onEdit,
  onOpenAddHost,
  onOpenTerminal,
  onOpenExecute,
  onOpenFiles,
  connectionProgress,
  highlightHost,
  onRemove,
  onBatchRemove,
  onRefresh,
  onConnect,
  onDisconnect,
  onImportOpensshTrust,
  onForgetOpenssh,
  onImportNetcatty,
}: Props) {
  const { t } = useI18n();
  const [confirmTarget, setConfirmTarget] = useState<string | null>(null);
  const [confirmBatch, setConfirmBatch] = useState(false);
  const [confirmGroupTarget, setConfirmGroupTarget] = useState<string | null>(null);
  const [newGroupName, setNewGroupName] = useState("");
  const [editingGroupId, setEditingGroupId] = useState<string | null>(null);
  const [editingGroupName, setEditingGroupName] = useState("");
  const [filters, setFilters] = useState({ env: "", role: "", owner: "", tag: "" });
  const [query, setQuery] = useState("");
  const [showAdvancedFilters, setShowAdvancedFilters] = useState(false);
  const [rowMenu, setRowMenu] = useState<{ host: HostProfile; x: number; y: number } | null>(null);
  const [sorting, setSorting] = useState<SortingState>([]);
  const [rowSelection, setRowSelection] = useState<RowSelectionState>({});
  const listRef = useRef<HTMLDivElement>(null);

  const hostCountsByGroup = useMemo(() => {
    const counts = new Map<string, number>();
    for (const host of hosts) {
      const group = host.group || "default";
      counts.set(group, (counts.get(group) ?? 0) + 1);
    }
    return counts;
  }, [hosts]);

  const filteredHosts = useMemo(
    () =>
      hosts.filter((host) => {
        if (selectedGroup !== ALL_GROUPS_ID && (host.group || "default") !== selectedGroup) {
          return false;
        }
        if (!matchesHostQuery(host, query)) return false;
        if (!matchesFilter(host.env, filters.env)) return false;
        if (!matchesFilter(host.role, filters.role)) return false;
        if (!matchesFilter(host.owner, filters.owner)) return false;
        if (!matchesTag(host.tags, filters.tag)) return false;
        return true;
      }),
    [hosts, filters, query, selectedGroup]
  );

  const activeFilterCount = [filters.env, filters.role, filters.owner, filters.tag].filter((value) =>
    value.trim()
  ).length;

  // K5: surface the supervisor's liveness/reconnect state, not just presence.
  function connectionState(name: string): ConnState {
    const status = connectionStatuses.find((s) => s.host === name);
    if (!status || !status.connected) {
      return { connected: false, dotClass: "bg-muted-foreground/40", label: t("Disconnected") };
    }
    if (status.reconnecting) {
      return {
        connected: true,
        dotClass: "bg-warning animate-pulse",
        label: status.last_error
          ? `${t("Reconnecting")}: ${status.last_error}`
          : t("Reconnecting"),
      };
    }
    if (status.healthy === false) {
      return {
        connected: true,
        dotClass: "bg-destructive",
        label: status.last_error ? `${t("Stale")}: ${status.last_error}` : t("Stale"),
      };
    }
    return { connected: true, dotClass: "bg-success", label: t("Connected") };
  }

  function proxyLabel(proxyId?: string | null): string | null {
    if (!proxyId) return null;
    const proxy = proxies.find((item) => item.id === proxyId);
    if (!proxy) return proxyId;
    return `${proxy.name} (${proxy.protocol})`;
  }

  const rows = useMemo<Row[]>(
    () =>
      filteredHosts.map((host) => {
        const connState = connectionState(host.name);
        return {
          host,
          connected: connState.connected,
          connState,
          address: `${host.user ? `${host.user}@` : ""}${host.host}:${host.port ?? 22}`,
        };
      }),
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [filteredHosts, connectionStatuses, t]
  );

  const columns = useMemo(
    () =>
      columnHelper.columns([
      selectColumn<Row>({ stopRowClick: true }),
      columnHelper.accessor((row) => row.host.name, {
        id: "name",
        header: t("Name"),
        cell: ({ row }) => {
          const name = row.original.host.name;
          const progress = connectionProgress?.host === name ? connectionProgress : null;
          return (
            <div className="min-w-0">
              <span className="flex min-w-0 items-center gap-2 font-semibold">
                <span
                  className={cn("size-2 shrink-0 rounded-full", row.original.connState.dotClass)}
                  title={row.original.connState.label}
                />
                <span className="truncate">{name}</span>
              </span>
              {progress && <HostConnectionProgressBar progress={progress} />}
            </div>
          );
        },
        enableHiding: false,
      }),
      columnHelper.accessor((row) => row.address, {
        id: "address",
        header: t("Host"),
        cell: ({ row }) => (
          <span className="block break-all font-mono text-xs text-muted-foreground">
            {row.original.address}
            {row.original.host.jump_host && ` via ${row.original.host.jump_host}`}
            {proxyLabel(row.original.host.proxy_id) &&
              ` · ${t("proxy")} ${proxyLabel(row.original.host.proxy_id)}`}
          </span>
        ),
      }),
      columnHelper.display({
        id: "tags",
        header: t("Tags (comma-separated)"),
        cell: ({ row }) =>
          row.original.host.tags && row.original.host.tags.length > 0 ? (
            <span className="flex flex-wrap gap-1">
              {row.original.host.tags.map((tag) => (
                <span
                  key={tag}
                  className="rounded bg-primary/10 px-1.5 py-0.5 text-[10px] font-medium text-primary"
                >
                  {tag}
                </span>
              ))}
            </span>
          ) : null,
      }),
      columnHelper.display({
        id: "meta",
        header: t("Details"),
        cell: ({ row }) => {
          const host = row.original.host;
          const humanOnly = host.ai_allowed === false;
          if (!humanOnly && !host.env && !host.role && !host.owner) return null;
          return (
            <span className="flex flex-wrap items-center gap-1.5 text-[10px] text-muted-foreground">
              {humanOnly && (
                <Badge variant="warning" title={t("AI and automation sources are refused on this host")}>
                  {t("Human only")}
                </Badge>
              )}
              {host.env && <span>{t("env={value}", { value: host.env })}</span>}
              {host.role && <span>{t("role={value}", { value: host.role })}</span>}
              {host.owner && <span>{t("owner={value}", { value: host.owner })}</span>}
            </span>
          );
        },
      }),
      columnHelper.accessor((row) => row.connected, {
        id: "status",
        header: t("Connected"),
        cell: ({ row }) => (
          <span className="text-xs text-muted-foreground">{row.original.connState.label}</span>
        ),
      }),
      columnHelper.display({
        id: "actions",
        header: "",
        enableHiding: false,
        cell: ({ row }) => {
          const host = row.original.host;
          const connected = row.original.connected;
          return (
            <div className="flex items-center justify-end gap-1">
              <Button
                variant="outline"
                size="sm"
                className="px-2"
                title={t("Open terminal {name}", { name: host.name })}
                onClick={(e) => {
                  e.stopPropagation();
                  onOpenTerminal?.(host.name);
                }}
              >
                <Terminal size={14} />
                {t("Terminal")}
              </Button>
              <Button
                variant="outline"
                size="sm"
                className="px-2"
                title={t("Execute on {name}", { name: host.name })}
                onClick={(e) => {
                  e.stopPropagation();
                  onOpenExecute?.(host.name);
                }}
              >
                <Play size={14} />
                {t("Execute")}
              </Button>
              <Button
                variant="outline"
                size="sm"
                className="px-2"
                title={t("Open SFTP {name}", { name: host.name })}
                onClick={(e) => {
                  e.stopPropagation();
                  onOpenFiles?.(host.name);
                }}
              >
                <FolderOpen size={14} />
                {t("SFTP")}
              </Button>
              <IconButton
                title={
                  connected
                    ? t("Disconnect {name}", { name: host.name })
                    : t("Connect {name}", { name: host.name })
                }
                onClick={(e) => {
                  e.stopPropagation();
                  connected ? onDisconnect(host.name) : onConnect(host.name);
                }}
              >
                {connected ? <PlugZap size={14} /> : <Plug size={14} />}
              </IconButton>
              <IconButton
                title={t("Edit {name}", { name: host.name })}
                onClick={(e) => {
                  e.stopPropagation();
                  onEdit(host);
                }}
              >
                <Edit3 size={14} />
              </IconButton>
              <IconButton
                title={t("More actions for {name}", { name: host.name })}
                aria-haspopup="menu"
                onClick={(e) => {
                  e.stopPropagation();
                  const rect = e.currentTarget.getBoundingClientRect();
                  setRowMenu({ host, x: rect.left, y: rect.bottom + 4 });
                }}
              >
                <MoreHorizontal size={14} />
              </IconButton>
            </div>
          );
        },
      }),
    ]),
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [t, proxies, onForgetOpenssh, connectionProgress, onOpenTerminal, onOpenExecute, onOpenFiles, onEdit, onConnect, onDisconnect]
  );

  const table = useTable({
    features: dataTableFeatures,
    data: rows,
    columns,
    state: { sorting, rowSelection },
    onSortingChange: setSorting,
    onRowSelectionChange: setRowSelection,
    getRowId: (row) => row.host.name,
    enableRowSelection: true,
    // v9 turns Shift-click into range selection; keep the v8 per-row toggle.
    enableRowRangeSelection: false,
  });

  const selectedNames = Object.keys(rowSelection).filter((name) => rowSelection[name]);

  useEffect(() => {
    if (!highlightHost) return;
    const row = [...(listRef.current?.querySelectorAll<HTMLElement>("[data-host]") ?? [])].find(
      (element) => element.dataset.host === highlightHost,
    );
    row?.scrollIntoView({ block: "nearest" });
  }, [highlightHost, rows]);

  return (
    <Card className="space-y-4 p-4">
      <div className="flex items-center gap-2 font-semibold">
        <Server size={16} className="text-muted-foreground" />
        {t("Hosts")}
        <Badge variant="secondary" className="ml-1 font-medium">
          {t("{shown} of {total} hosts", { shown: filteredHosts.length, total: hosts.length })}
        </Badge>
        <ColumnVisibilityMenu table={table} label={t("Toggle columns")} />
        <IconButton onClick={onRefresh} title={t("Refresh hosts")}>
          <RefreshCw size={15} />
        </IconButton>
        <IconButton
          onClick={onImportOpensshTrust}
          title={t("Import trust from OpenSSH (~/.ssh/known_hosts)")}
        >
          <ShieldCheck size={15} />
        </IconButton>
        <Button size="sm" className="ml-auto" onClick={onOpenAddHost}>
          <Plus size={14} />
          {t("Add Host")}
        </Button>
      </div>

      <HostPolicyLine host={selectedNames.length === 1 ? selectedNames[0] : null} />

      <div className="rounded-lg border border-border bg-muted/40 p-3">
        <div className="mb-2 flex items-center gap-1.5 text-xs font-bold text-muted-foreground">
          <Folder size={14} />
          {t("Groups")}
        </div>
        <div className="grid gap-1.5">
          <div className="grid grid-cols-[minmax(0,1fr)_auto_auto] items-center gap-1">
            <button
              type="button"
              className={cn(
                "flex items-center justify-between gap-2 rounded-md border px-2.5 py-1.5 text-left text-sm transition-colors",
                selectedGroup === ALL_GROUPS_ID
                  ? "border-primary/40 bg-primary/10 text-primary"
                  : "border-border bg-card hover:bg-muted"
              )}
              onClick={() => onGroupSelect(ALL_GROUPS_ID)}
            >
              <span className="truncate">{t("All hosts")}</span>
              <span className="text-xs text-muted-foreground">{hosts.length}</span>
            </button>
          </div>
          {groups.map((group) => {
            const isDefault = group.id === "default";
            const editing = editingGroupId === group.id;
            return (
              <div
                key={group.id}
                className="grid grid-cols-[minmax(0,1fr)_auto_auto] items-center gap-1"
              >
                {editing ? (
                  <>
                    <Input
                      className="h-8"
                      value={editingGroupName}
                      onChange={(event) => setEditingGroupName(event.target.value)}
                      autoFocus
                    />
                    <IconButton
                      title={t("Save")}
                      onClick={() => {
                        onRenameGroup(group.id, editingGroupName);
                        setEditingGroupId(null);
                        setEditingGroupName("");
                      }}
                    >
                      <Save size={13} />
                    </IconButton>
                    <IconButton
                      title={t("Cancel")}
                      onClick={() => {
                        setEditingGroupId(null);
                        setEditingGroupName("");
                      }}
                    >
                      <X size={13} />
                    </IconButton>
                  </>
                ) : (
                  <>
                    <button
                      className={cn(
                        "flex items-center justify-between gap-2 rounded-md border px-2.5 py-1.5 text-left text-sm transition-colors",
                        selectedGroup === group.id
                          ? "border-primary/40 bg-primary/10 text-primary"
                          : "border-border bg-card hover:bg-muted"
                      )}
                      onClick={() => onGroupSelect(group.id)}
                    >
                      <span className="truncate">{group.name}</span>
                      <span className="text-xs text-muted-foreground">
                        {hostCountsByGroup.get(group.id) ?? 0}
                      </span>
                    </button>
                    <IconButton
                      title={t("Rename group")}
                      onClick={() => {
                        setEditingGroupId(group.id);
                        setEditingGroupName(group.name);
                      }}
                    >
                      <Edit3 size={13} />
                    </IconButton>
                    {!isDefault && (
                      <IconButton
                        variant="danger"
                        title={t("Delete group")}
                        onClick={() => setConfirmGroupTarget(group.id)}
                      >
                        <Trash2 size={13} />
                      </IconButton>
                    )}
                  </>
                )}
              </div>
            );
          })}
        </div>
        <div className="mt-2 grid grid-cols-[minmax(0,1fr)_auto] gap-1.5">
          <Input
            className="h-8"
            value={newGroupName}
            onChange={(event) => setNewGroupName(event.target.value)}
            placeholder={t("New group")}
          />
          <Button
            variant="secondary"
            size="sm"
            onClick={() => {
              onCreateGroup(newGroupName);
              setNewGroupName("");
            }}
          >
            <Plus size={13} />
            {t("Add")}
          </Button>
        </div>
      </div>

      <div className="flex flex-wrap items-center gap-2">
        <div className="relative min-w-0 flex-1">
          <Search
            size={14}
            className="pointer-events-none absolute left-2.5 top-1/2 -translate-y-1/2 text-muted-foreground"
          />
          <Input
            className="h-8 pl-8 pr-8"
            value={query}
            onChange={(event) => setQuery(event.target.value)}
            placeholder={t("Search hosts, addresses, tags")}
          />
          {query && (
            <IconButton
              variant="ghost"
              size="sm"
              title={t("Clear search")}
              className="absolute right-0.5 top-1/2 -translate-y-1/2"
              onClick={() => setQuery("")}
            >
              <X size={14} />
            </IconButton>
          )}
        </div>
        <Button
          variant={showAdvancedFilters ? "secondary" : "outline"}
          size="sm"
          aria-expanded={showAdvancedFilters}
          onClick={() => setShowAdvancedFilters((open) => !open)}
        >
          {showAdvancedFilters ? <ChevronUp size={14} /> : <ChevronDown size={14} />}
          {t("Attribute filters")}
          {activeFilterCount > 0 && (
            <Badge className="min-w-5 justify-center px-1.5">{activeFilterCount}</Badge>
          )}
        </Button>
      </div>

      {showAdvancedFilters && (
        <div className="grid grid-cols-4 gap-2 max-sm:grid-cols-2">
          <Input
            className="h-8"
            value={filters.env}
            onChange={(e) => setFilters({ ...filters, env: e.target.value })}
            placeholder={t("env")}
          />
          <Input
            className="h-8"
            value={filters.role}
            onChange={(e) => setFilters({ ...filters, role: e.target.value })}
            placeholder={t("role")}
          />
          <Input
            className="h-8"
            value={filters.owner}
            onChange={(e) => setFilters({ ...filters, owner: e.target.value })}
            placeholder={t("owner")}
          />
          <Input
            className="h-8"
            value={filters.tag}
            onChange={(e) => setFilters({ ...filters, tag: e.target.value })}
            placeholder={t("tag")}
          />
        </div>
      )}

      {selectedNames.length > 0 && (
        <div className="flex items-center gap-2 rounded-lg border border-border bg-muted/40 px-3 py-2">
          <span className="text-xs text-muted-foreground">
            {t("{count} selected", { count: selectedNames.length })}
          </span>
          <Button
            variant="destructive"
            size="sm"
            className="ml-auto"
            onClick={() => setConfirmBatch(true)}
          >
            <Trash2 size={13} />
            {t("Remove selected")}
          </Button>
        </div>
      )}

      <div ref={listRef} className="max-h-[min(70vh,calc(100vh-16rem))] overflow-auto pr-0.5">
        {hosts.length === 0 ? (
          <EmptyState
            icon={Server}
            title={t("No hosts configured")}
            description={t("Add a host, or import a Netcatty backup.")}
            action={{ label: t("Import from Netcatty"), onClick: onImportNetcatty }}
          />
        ) : filteredHosts.length === 0 ? (
          <EmptyState icon={Server} title={t("No hosts match filters")} />
        ) : (
          <DataTable
            table={table}
            minWidth={860}
            wrapperClassName="contents"
            onRowClick={(row) => onSelect(row.original.host.name)}
            rowAttrs={(row) => ({ "data-host": row.original.host.name })}
            rowClassName={(row) =>
              cn(
                "cursor-pointer border-b border-border transition-colors last:border-b-0",
                row.original.host.name === selectedHost ? "bg-canvas-2" : "hover:bg-muted/50",
                row.original.host.name === highlightHost && "bg-primary/15 ring-1 ring-inset ring-primary",
                !row.original.connected && "opacity-75"
              )
            }
          />
        )}
      </div>

      {rowMenu && (
        <ContextMenu
          x={rowMenu.x}
          y={rowMenu.y}
          onClose={() => setRowMenu(null)}
          items={[
            {
              label: t("Forget {name} in OpenSSH known_hosts", { name: rowMenu.host.name }),
              onSelect: () => onForgetOpenssh(rowMenu.host),
            },
            {
              label: t("Remove {name}", { name: rowMenu.host.name }),
              danger: true,
              onSelect: () => setConfirmTarget(rowMenu.host.name),
            },
          ]}
        />
      )}

      {confirmTarget && (
        <ConfirmDialog
          title={t("Remove host {name}?", { name: confirmTarget })}
          note={
            <InlineAlert>
              {t("Any open sessions or forwards to this host will become orphaned.")}
            </InlineAlert>
          }
          confirmLabel={t("Remove")}
          danger
          onConfirm={() => {
            onRemove(confirmTarget);
            setConfirmTarget(null);
          }}
          onCancel={() => setConfirmTarget(null)}
        />
      )}

      {confirmBatch && (
        <ConfirmDialog
          title={t("Remove {count} selected hosts?", { count: selectedNames.length })}
          note={
            <InlineAlert>
              {t("Any open sessions or forwards to these hosts will become orphaned.")}
            </InlineAlert>
          }
          confirmLabel={t("Remove")}
          danger
          onConfirm={() => {
            onBatchRemove(selectedNames);
            setRowSelection({});
            setConfirmBatch(false);
          }}
          onCancel={() => setConfirmBatch(false)}
        />
      )}

      {confirmGroupTarget && (
        <ConfirmDialog
          title={t("Delete group {name}?", {
            name:
              groups.find((group) => group.id === confirmGroupTarget)?.name ?? confirmGroupTarget,
          })}
          note={
            <InlineAlert>{t("Hosts in this group will move to Default.")}</InlineAlert>
          }
          confirmLabel={t("Delete")}
          danger
          onConfirm={async () => {
            await onDeleteGroup(confirmGroupTarget);
            setConfirmGroupTarget(null);
          }}
          onCancel={() => setConfirmGroupTarget(null)}
        />
      )}
    </Card>
  );
}

function HostConnectionProgressBar({ progress }: { progress: HostConnectionProgress }) {
  const percent = Math.round(Math.max(0, Math.min(100, progress.percent)));
  return (
    <div className="mt-1 min-w-[8rem]">
      <div className="flex items-center gap-2 text-[10px] font-medium text-muted-foreground">
        <span className="min-w-0 flex-1 truncate">{progress.message}</span>
        <span className="shrink-0 tabular-nums">{percent}%</span>
      </div>
      <div
        className="mt-0.5 h-1 overflow-hidden rounded-full bg-border"
        role="progressbar"
        aria-valuemin={0}
        aria-valuemax={100}
        aria-valuenow={percent}
        aria-busy={progress.busy}
        aria-label={progress.message}
      >
        <div
          className="h-full rounded-full bg-primary transition-all duration-300"
          style={{ width: `${Math.max(5, percent)}%` }}
        />
      </div>
    </div>
  );
}

function matchesHostQuery(host: HostProfile, query: string): boolean {
  const needle = query.trim().toLowerCase();
  if (!needle) return true;
  const fields = [
    host.name,
    host.host,
    host.user,
    host.env,
    host.role,
    host.owner,
    ...(host.tags ?? []),
  ];
  return fields.some((field) => (field ?? "").toLowerCase().includes(needle));
}

function matchesFilter(value: string | null | undefined, filter: string): boolean {
  const normalized = filter.trim().toLowerCase();
  if (!normalized) return true;
  return (value ?? "").toLowerCase().includes(normalized);
}

function matchesTag(tags: string[] | null | undefined, filter: string): boolean {
  const normalized = filter.trim().toLowerCase();
  if (!normalized) return true;
  return (tags ?? []).some((item) => item.toLowerCase().includes(normalized));
}

export default memo(HostList);
