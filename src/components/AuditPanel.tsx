import { Clipboard, History, RefreshCw, RotateCcw, SlidersHorizontal, Trash2, X } from "lucide-react";
import { memo, useCallback, useEffect, useMemo, useState } from "react";
import {
  createColumnHelper,
  useTable,
  type RowSelectionState,
  type SortingState,
} from "@tanstack/react-table";
import { useI18n } from "../i18n";
import { api } from "../api";
import type { AuditDecision, AuditEntry, RiskLevel } from "../types";
import AuditDetailDrawer from "./AuditDetailDrawer";
import RiskBadge from "./RiskBadge";
import { Badge, type BadgeProps } from "./ui/badge";
import { Button } from "./ui/button";
import { Card } from "./ui/card";
import { ColumnVisibilityMenu, DataTable, dataTableFeatures, selectColumn } from "./ui/data-table";
import { confirmDialog } from "./ui/dialog";
import { IconButton } from "./ui/icon-button";
import { Input } from "./ui/input";
import { Select } from "./ui/select";
import { EmptyState } from "./ui/state";
import { useToast } from "./ui/toast";
import { cn } from "../lib/utils";
import { formatDateTime } from "../lib/format";
import { labelCls } from "../lib/ui-classes";

// v3: result three-state — approved/executed ok = low green, failed = high red,
// no exit recorded (auto/blocked paths) = text-3 faint.
const RESULT_DOT: Record<"ok" | "fail" | "none", string> = {
  ok: "bg-risk-low",
  fail: "bg-risk-high",
  none: "bg-muted-foreground/50",
};

const DECISION_LABEL: Record<AuditDecision, string> = {
  approved: "Approved",
  approved_rewritten: "Approved (edited)",
  rejected: "Rejected",
  timed_out: "Timed out",
  auto_allowed: "Auto-allowed",
  blocked: "Blocked",
};

const DECISION_VARIANT: Record<AuditDecision, NonNullable<BadgeProps["variant"]>> = {
  approved: "success",
  // Same colour as a plain approval: it ran, a person allowed it. The label
  // carries the difference, which is what a reviewer scanning the column needs.
  approved_rewritten: "success",
  rejected: "destructive",
  timed_out: "warning",
  auto_allowed: "secondary",
  blocked: "destructive",
};

// Command cells are tinted with the risk family of the entry (full-row, since
// matched-rule fragment data is not available from the backend yet).
const COMMAND_TINT: Record<RiskLevel, string> = {
  low: "text-risk-low",
  medium: "text-risk-medium",
  high: "text-risk-high",
  blocked: "text-risk-high",
};

// Filter chips: selected chip = solid risk color with canvas-0 text, idle = risk outline.
const CHIP_ACTIVE: Record<RiskLevel, string> = {
  low: "border-transparent bg-risk-low text-canvas-0",
  medium: "border-transparent bg-risk-medium text-canvas-0",
  high: "border-transparent bg-risk-high text-canvas-0",
  blocked: "border-transparent bg-risk-high text-canvas-0",
};

const CHIP_IDLE: Record<RiskLevel, string> = {
  low: "border-risk-low/50 text-risk-low hover:border-risk-low",
  medium: "border-risk-medium/50 text-risk-medium hover:border-risk-medium",
  high: "border-risk-high/50 text-risk-high hover:border-risk-high",
  blocked: "border-risk-high/50 text-risk-high hover:border-risk-high",
};

// J3: cap mounted rows so a large `limit` query never renders thousands of nodes.
const RENDER_CAP_STEP = 200;

type Props = {
  /** Entries after range/host/source/search, before the risk cut. Chip counts use this. */
  audit: AuditEntry[];
  onRefresh: () => void | Promise<void>;
  /** v3 §3.3/§3.4: replay an audit row in the terminal drawer. Optional — the
   *  replay column only renders when a handler is provided. */
  onReplay?: (entry: AuditEntry) => void;
  onEditAndExecute?: (entry: AuditEntry) => void;
  host?: string;
  riskLevel?: RiskLevel | "";
  source?: string;
  search?: string;
  onHostChange?: (host: string) => void;
  onRiskLevelChange?: (level: RiskLevel | "") => void;
  onSourceChange?: (source: string) => void;
  onSearchChange?: (search: string) => void;
  onClearFilters?: () => void;
  loading?: boolean;
};

const columnHelper = createColumnHelper<typeof dataTableFeatures, AuditEntry>();

function AuditPanel({
  audit,
  onRefresh,
  onReplay,
  onEditAndExecute,
  host = "",
  riskLevel = "",
  source = "",
  search = "",
  onHostChange,
  onRiskLevelChange,
  onSourceChange,
  onSearchChange,
  onClearFilters,
  loading = false,
}: Props) {
  const { t } = useI18n();
  const { showToast } = useToast();
  const [showFilters, setShowFilters] = useState(false);
  const [limit, setLimit] = useState(50);
  const [renderCap, setRenderCap] = useState(RENDER_CAP_STEP);
  const [sorting, setSorting] = useState<SortingState>([{ id: "ts", desc: true }]);
  const [rowSelection, setRowSelection] = useState<RowSelectionState>({});
  const [detail, setDetail] = useState<AuditEntry | null>(null);

  const closeDetail = useCallback(() => setDetail(null), []);

  useEffect(() => {
    setRenderCap(RENDER_CAP_STEP);
  }, [host, riskLevel, source, search]);

  useEffect(() => {
    setDetail((current) => {
      if (!current) return current;
      return audit.find((entry) => entry.id === current.id) ?? current;
    });
  }, [audit]);

  function parseLimit(value: string): number {
    const parsed = Number(value);
    if (!Number.isFinite(parsed)) return 50;
    return Math.min(500, Math.max(1, Math.trunc(parsed)));
  }

  function applyFilters() {
    setRenderCap(RENDER_CAP_STEP);
    onHostChange?.(host.trim());
    onRiskLevelChange?.(riskLevel);
    onSearchChange?.(search.trim());
  }

  function clearFilters() {
    setLimit(50);
    setRenderCap(RENDER_CAP_STEP);
    onClearFilters?.();
  }

  const columns = useMemo(
    () =>
      columnHelper.columns([
      selectColumn<AuditEntry>({ stopRowClick: true }),
      columnHelper.accessor("ts", {
        header: t("time"),
        cell: (info) => (
          <span className="font-mono text-xs text-faint">
            {formatDateTime(info.getValue())}
          </span>
        ),
      }),
      columnHelper.accessor("host", {
        header: t("host"),
        cell: (info) => <strong className="truncate font-semibold">{info.getValue()}</strong>,
      }),
      columnHelper.accessor("command", {
        header: t("Command"),
        enableSorting: false,
        cell: (info) => (
          <code
            className={cn(
              "block truncate font-mono text-sm",
              COMMAND_TINT[info.row.original.risk_level ?? "low"]
            )}
            title={
              info.row.original.original_command
                ? t("Approver rewrote: {original}", { original: info.row.original.original_command })
                : undefined
            }
          >
            {info.getValue()}
          </code>
        ),
      }),
      columnHelper.accessor("duration_ms", {
        id: "duration_ms",
        header: t("Duration"),
        cell: (info) => {
          const exit = info.row.original.exit_code;
          const result: "ok" | "fail" | "none" =
            exit === null ? "none" : exit === 0 ? "ok" : "fail";
          return (
            <span className="flex items-center gap-1.5 font-mono text-xs not-italic text-faint">
              <span className={cn("size-1.5 shrink-0 rounded-full", RESULT_DOT[result])} aria-hidden />
              exit={exit ?? "signal"} {info.getValue()}ms
            </span>
          );
        },
      }),
      columnHelper.accessor("risk_level", {
        header: t("Risk level"),
        cell: (info) => <RiskBadge level={info.getValue() ?? "low"} hideLow />,
      }),
      columnHelper.accessor("decision", {
        header: t("Decision"),
        cell: (info) => {
          const decision = info.getValue();
          if (!decision) return null;
          return (
            <Badge
              variant={DECISION_VARIANT[decision]}
              title={info.row.original.decided_by ?? undefined}
            >
              {t(DECISION_LABEL[decision])}
            </Badge>
          );
        },
      }),
      // v3: replay raises the terminal drawer and re-runs the command (§3.4).
      ...(onReplay
        ? [
            columnHelper.display({
              id: "replay",
              header: () => null,
              cell: ({ row }) => (
                <IconButton
                  className="size-6"
                  title={t("Replay")}
                  onClick={(event) => {
                    event.stopPropagation();
                    onReplay(row.original);
                  }}
                >
                  <RotateCcw size={13} />
                </IconButton>
              ),
              enableSorting: false,
              enableHiding: false,
            }),
          ]
        : []),
    ]),
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [t, onReplay]
  );

  const visible = useMemo(
    () => (riskLevel ? audit.filter((entry) => entry.risk_level === riskLevel) : audit),
    [audit, riskLevel],
  );

  const table = useTable({
    features: dataTableFeatures,
    data: visible,
    columns,
    state: { sorting, rowSelection },
    onSortingChange: setSorting,
    onRowSelectionChange: setRowSelection,
    getRowId: (row) => row.id,
    enableRowSelection: true,
    // v9 turns Shift-click into range selection; keep the v8 per-row toggle.
    enableRowRangeSelection: false,
  });

  const rows = table.getRowModel().rows;
  const limitedCount = Math.min(rows.length, limit);
  const shownRows = rows.slice(0, Math.min(renderCap, limit));
  const selectedIds = Object.keys(rowSelection).filter((id) => rowSelection[id]);

  // Counts stay on the pre-risk set (`audit`), so choosing high does not zero the others.
  const riskCounts = useMemo(() => {
    const counts: Record<RiskLevel | "all", number> = {
      all: audit.length,
      low: 0,
      medium: 0,
      high: 0,
      blocked: 0,
    };
    for (const entry of audit) counts[entry.risk_level] += 1;
    return counts;
  }, [audit]);

  function selectRisk(level: RiskLevel | "") {
    onRiskLevelChange?.(level);
  }

  const activeChips: Array<{ key: string; label: string; clear: () => void }> = [];
  if (host.trim()) {
    activeChips.push({
      key: "host",
      label: t("Host: {value}", { value: host.trim() }),
      clear: () => onHostChange?.(""),
    });
  }
  if (source) {
    activeChips.push({
      key: "source",
      label: t("Source: {value}", { value: source === "unknown" ? t("unknown") : source }),
      clear: () => onSourceChange?.(""),
    });
  }
  if (riskLevel) {
    activeChips.push({
      key: "risk",
      label: t("Risk: {value}", { value: t(riskLevel) }),
      clear: () => onRiskLevelChange?.(""),
    });
  }
  if (search.trim()) {
    activeChips.push({
      key: "search",
      label: t("Search: {value}", { value: search.trim() }),
      clear: () => onSearchChange?.(""),
    });
  }

  function copySelectedAsJson() {
    const selected = audit.filter((entry) => rowSelection[entry.id]);
    // Both branches have to be reachable: `navigator.clipboard` is absent
    // outside a secure context, and reading `.writeText` off it throws
    // synchronously -- before any `.then`/`.catch` exists to report anything.
    const clipboard = navigator.clipboard;
    if (!clipboard?.writeText) {
      showToast("error", t("Clipboard is not available in this context."));
      return;
    }
    clipboard
      .writeText(JSON.stringify(selected, null, 2))
      .then(() => showToast("success", t("Copied {count} entries to clipboard", { count: selected.length })))
      .catch((err) => showToast("error", String(err)));
  }

  return (
    <>
    <Card className="space-y-3 p-4">
      <div className="flex items-center gap-2 font-semibold">
        <History size={16} className="text-muted-foreground" />
        {t("Audit")}
        <ColumnVisibilityMenu table={table} label={t("Toggle columns")} />
        <IconButton
          onClick={() => setShowFilters(!showFilters)}
          title={t("Toggle filters")}
        >
          <SlidersHorizontal size={15} />
        </IconButton>
        <IconButton onClick={() => void onRefresh()} title={t("Refresh audit")}>
          <RefreshCw size={15} />
        </IconButton>
        <IconButton
          onClick={async () => {
            const confirmed = await confirmDialog({
              title: t("Clear audit"),
              description: t(
                "Erase the whole audit trail? This cannot be undone — rotated files are removed too."
              ),
              confirmLabel: t("Clear audit"),
              danger: true,
            });
            if (!confirmed) return;
            try {
              await api.clearAudit();
              showToast("success", t("Audit cleared"));
              onRefresh();
            } catch (err) {
              showToast("error", String(err));
            }
          }}
          title={t("Clear audit")}
        >
          <Trash2 size={15} />
        </IconButton>
      </div>

      {/* v3: risk filter chips — counts ignore the risk cut, so other levels stay visible */}
      <div className="flex flex-wrap items-center gap-1.5">
        <button
          type="button"
          aria-pressed={riskLevel === ""}
          onClick={() => selectRisk("")}
          className={cn(
            "cursor-pointer rounded-full border px-2.5 py-0.5 font-mono text-[10.5px] font-bold uppercase tracking-wide transition-colors",
            riskLevel === ""
              ? "border-transparent bg-foreground text-background"
              : "border-border text-muted-foreground hover:border-edge-strong hover:text-foreground"
          )}
        >
          {t("all")} {riskCounts.all}
        </button>
        {(Object.keys(CHIP_ACTIVE) as RiskLevel[]).map((level) => (
          <button
            key={level}
            type="button"
            aria-pressed={riskLevel === level}
            onClick={() => selectRisk(level)}
            className={cn(
              "cursor-pointer rounded-full border px-2.5 py-0.5 font-mono text-[10.5px] font-bold uppercase tracking-wide transition-colors",
              riskLevel === level ? CHIP_ACTIVE[level] : CHIP_IDLE[level]
            )}
          >
            {t(level)} {riskCounts[level]}
          </button>
        ))}
      </div>

      <Input
        value={search}
        onChange={(event) => onSearchChange?.(event.target.value)}
        placeholder={t("Search audit")}
        aria-label={t("Search audit")}
        className="h-8 max-w-sm"
      />

      {activeChips.length > 0 && (
        <div className="flex flex-wrap items-center gap-1.5">
          <span className="text-xs text-muted-foreground">{t("Active filters")}</span>
          {activeChips.map((chip) => (
            <button
              key={chip.key}
              type="button"
              onClick={chip.clear}
              className="inline-flex cursor-pointer appearance-none items-center gap-1 rounded-full border border-border bg-muted/50 px-2 py-0.5 text-xs text-foreground"
            >
              {chip.label}
              <X size={12} />
            </button>
          ))}
          <button
            type="button"
            onClick={clearFilters}
            className="cursor-pointer appearance-none border-0 bg-transparent px-1 text-xs text-muted-foreground hover:text-foreground"
          >
            {t("Clear filters")}
          </button>
        </div>
      )}

      {showFilters && (
        <div className="grid grid-cols-[1fr_1fr_100px_auto] items-end gap-2.5 max-md:grid-cols-1">
          <label className={labelCls}>
            {t("Host")}
            <Input
              value={host}
              onChange={(e) => onHostChange?.(e.target.value)}
              placeholder={t("all hosts")}
            />
          </label>
          <label className={labelCls}>
            {t("Risk level")}
            <Select
              value={riskLevel}
              onChange={(e) => onRiskLevelChange?.(e.target.value as RiskLevel | "")}
            >
              <option value="">{t("all")}</option>
              <option value="low">{t("low")}</option>
              <option value="medium">{t("medium")}</option>
              <option value="high">{t("high")}</option>
              <option value="blocked">{t("blocked")}</option>
            </Select>
          </label>
          <label className={labelCls}>
            {t("Limit")}
            <Input
              type="number"
              min={1}
              max={500}
              value={limit}
              onChange={(e) => setLimit(parseLimit(e.target.value))}
            />
          </label>
          <div className="flex items-end gap-1.5">
            <Button onClick={applyFilters}>{t("Apply")}</Button>
            <Button variant="secondary" onClick={clearFilters}>
              {t("Clear")}
            </Button>
          </div>
        </div>
      )}

      {selectedIds.length > 0 && (
        <div className="flex items-center gap-2 rounded-lg border border-border bg-muted/40 px-3 py-2">
          <span className="text-xs text-muted-foreground">
            {t("{count} selected", { count: selectedIds.length })}
          </span>
          <Button variant="secondary" size="sm" className="ml-auto" onClick={copySelectedAsJson}>
            <Clipboard size={13} />
            {t("Copy selected as JSON")}
          </Button>
        </div>
      )}

      {loading && audit.length === 0 ? null : visible.length === 0 ? (
        <EmptyState
          icon={History}
          title={t(audit.length === 0 ? "No commands executed yet" : "No audit entries match these filters")}
        />
      ) : (
        <DataTable
          table={table}
          rows={shownRows}
          minWidth={640}
          onRowClick={(row) => setDetail(row.original)}
          rowClassName={(row) =>
            cn(
              "cursor-pointer border-t border-border",
              (row.original.risk_level === "high" || row.original.risk_level === "blocked") &&
                "bg-risk-high/5"
            )
          }
          footer={
            limitedCount > shownRows.length ? (
              <button
                type="button"
                onClick={() => setRenderCap((c) => c + RENDER_CAP_STEP)}
                className="w-full border-t border-border pt-2 text-center text-xs text-muted-foreground hover:text-foreground"
              >
                {t("Show more ({count} hidden)", { count: limitedCount - shownRows.length })}
              </button>
            ) : null
          }
        />
      )}
    </Card>
    <AuditDetailDrawer
      entry={detail}
      onClose={closeDetail}
      onReplay={
        onReplay
          ? (entry) => {
              onReplay(entry);
              setDetail(null);
            }
          : undefined
      }
      onEditAndExecute={
        onEditAndExecute
          ? (entry) => {
              onEditAndExecute(entry);
              setDetail(null);
            }
          : undefined
      }
    />
    </>
  );
}

export default memo(AuditPanel);
