import { findLog, type TelemetryLog } from "./telemetry-log";
import { isComposerLine } from "./tmux-helpers";

/**
 * One idle footer: the `│` composer rows, the gap row below them, and the
 * status row. `start` is the first footer-owned row (the first composer
 * row). `gap` is the row after the last input row. Input rows are
 * `[input, gap)`; `status` is the last row.
 */
export type FooterBlock = {
  start: number;
  input: number;
  gap: number;
  status: number;
};

type FileApprovalBlock = {
  topDivider: number;
  bottomDivider: number;
  lines: string[];
  text: string;
};


/** A current composer row: every visible input row leads with the `│` rail. */
export function isInputRow(line: string): boolean {
  return isComposerLine(normalizeGridLine(line));
}

export function isDividerRow(line: string): boolean {
  const normalized = normalizeGridLine(line);
  if (normalized.length < 8) return false;
  const dividerChars = (
    normalized.match(/[\u2500\u2501\u2550\u2574-\u257f]/g) ?? []
  ).length;
  return dividerChars >= Math.floor(normalized.length * 0.6);
}

function isFooterStatusRow(line: string): boolean {
  const normalized = normalizeGridLine(line).trim();
  return (
    normalized.length > 0 &&
    !isDividerRow(normalized) &&
    !isInputRow(normalized)
  );
}

function isBlankRow(line: string): boolean {
  return normalizeGridLine(line).trim().length === 0;
}

function isInputContinuationRow(line: string): boolean {
  const normalized = normalizeGridLine(line);
  return normalized.trim().length === 0 || normalized.startsWith("  ");
}

function normalizeGridLine(line: string): string {
  if (line.startsWith("|") && line.endsWith("|") && line.length >= 2) {
    return line.slice(1, -1).trimEnd();
  }
  return line;
}

export function findFooterBlocks(grid: string[]): FooterBlock[] {
  const blocks: FooterBlock[] = [];
  for (let i = 0; i < grid.length; i++) {
    if (!isInputRow(grid[i]!)) continue;
    if (i > 0 && isInputRow(grid[i - 1]!)) continue;
    let gap = i + 1;
    while (gap < grid.length && isInputRow(grid[gap]!)) gap++;
    const status = gap + 1;
    // The status row is the last painted footer row: exactly one gap row
    // separates it from the input, and nothing is painted below it.
    if (
      status < grid.length &&
      (isBlankRow(grid[gap]!) || isDividerRow(grid[gap]!)) &&
      isFooterStatusRow(grid[status]!) &&
      grid.slice(status + 1).every(isBlankRow)
    ) {
      const hasTopDivider = i > 0 && isDividerRow(grid[i - 1]!);
      blocks.push({ start: hasTopDivider ? i - 1 : i, input: i, gap, status });
    }
  }
  if (blocks.length > 0) return blocks;
  return findRecordedTapeFooterBlocks(grid);
}

// Checked-in render-bug tapes predate the rail: `❯ ` at column 0 led the first
// input row and two spaces led continuations, bounded by full-width rules.
// Indented carets are decision choices, never input.
function findRecordedTapeFooterBlocks(grid: string[]): FooterBlock[] {
  const blocks: FooterBlock[] = [];
  for (let i = 0; i < grid.length; i++) {
    if (!/^❯(?:[ \t]|$)/.test(normalizeGridLine(grid[i]!))) continue;
    let gap = i + 1;
    while (gap < grid.length && !isDividerRow(grid[gap]!)) gap++;
    const status = gap + 1;
    if (status >= grid.length) continue;
    if (!isFooterStatusRow(grid[status]!)) continue;
    if (!grid.slice(i + 1, gap).every(isInputContinuationRow)) continue;
    const hasTopDivider = i > 0 && isDividerRow(grid[i - 1]!);
    blocks.push({ start: hasTopDivider ? i - 1 : i, input: i, gap, status });
  }
  return blocks;
}

export function assertSingleFooter(
  grid: string[],
  failures: string[],
  label: string,
): FooterBlock | null {
  const footers = findFooterBlocks(grid);
  if (footers.length !== 1) {
    failures.push(`${label}: expected exactly one footer, found ${footers.length}`);
    return footers[0] ?? null;
  }
  return footers[0]!;
}

export function findActiveFileApprovalBlock(
  grid: string[],
): FileApprovalBlock | null {
  const wholeScreen = grid.map(normalizeGridLine);
  const screenText = wholeScreen.join("\n");
  if (
    screenText.includes("Apply this change?") ||
    screenText.includes("Reveal that this file already matches?")
  ) {
    return {
      topDivider: 0,
      bottomDivider: Math.max(0, wholeScreen.length - 1),
      lines: wholeScreen,
      text: screenText,
    };
  }

  const dividers = grid.flatMap((line, index) =>
    isDividerRow(line) ? [index] : []
  );
  for (let index = dividers.length - 2; index >= 0; index--) {
    const topDivider = dividers[index]!;
    const bottomDivider = dividers[index + 1]!;
    const lines = grid
      .slice(topDivider + 1, bottomDivider)
      .map(normalizeGridLine);
    const text = lines.join("\n");
    if (
      text.includes("Apply this change?") ||
      text.includes("Reveal that this file already matches?")
    ) {
      return { topDivider, bottomDivider, lines, text };
    }
  }
  return null;
}

export function assertPaneContains(
  pane: string,
  token: string,
  failures: string[],
  label: string,
): void {
  if (!pane.includes(token) && !visibleText(pane).includes(visibleText(token))) {
    failures.push(`${label}: pane is missing ${token}`);
  }
}

export function visibleText(value: string): string {
  return value.replace(/\s+/g, "");
}

export function assertTraceInvariants(
  trace: readonly TelemetryLog[],
  failures: string[],
  label: string,
  opts: { allowFooterClean?: boolean; requireToolCall?: boolean } = {},
): void {
  if (!opts.allowFooterClean && findLog(trace, { scope: "footer.clean" })) {
    failures.push(`${label}: clean footer trace emitted during idle stress`);
  }
  if (opts.requireToolCall && !findLog(trace, { scope: "tool", event: "tool_call" })) {
    failures.push(`${label}: trace did not include a tool call`);
  }
  assertTraceGeometry(trace, failures, label);
}

function assertTraceGeometry(
  trace: readonly TelemetryLog[],
  failures: string[],
  label: string,
): void {
  let activeRows: number | null = null;
  let activeCols: number | null = null;

  for (const [index, record] of trace.entries()) {
    const line = record.body;
    const layout = /layout=(\d+)x(\d+)/.exec(line);
    if (layout) {
      activeCols = parseInt(layout[1]!, 10);
      activeRows = parseInt(layout[2]!, 10);
      if (activeCols <= 0 || activeRows <= 0) {
        failures.push(`${label}: invalid layout at trace line ${index + 1}`);
      }
    }

    if (record.scope === "paint" && line.includes("transcript_select")) {
      const top = numberField(line, "top");
      const bottom = numberField(line, "bottom");
      if (top !== null && bottom !== null) {
        assertRange(top, bottom, activeRows, failures, label, index, "transcript_select");
      }
    }

    if (record.scope === "paint" && line.includes("transcript_diff")) {
      const band = /band=(\d+)\.\.(\d+)/.exec(line);
      const lastVisibleRow = numberField(line, "last_visible_row");
      const replaceableStartRow = numberField(line, "replaceable_start_row");
      if (band) {
        assertRange(
          parseInt(band[1]!, 10),
          parseInt(band[2]!, 10),
          activeRows,
          failures,
          label,
          index,
          "transcript_diff band",
        );
      }
      assertRow(lastVisibleRow, activeRows, failures, label, index, "last_visible_row");
      assertRow(
        replaceableStartRow,
        activeRows,
        failures,
        label,
        index,
        "replaceable_start_row",
      );
    }

    if (record.scope === "paint" && line.includes("footer_layout")) {
      assertRow(numberField(line, "top"), activeRows, failures, label, index, "footer top");
      assertRow(
        numberField(line, "top_divider"),
        activeRows,
        failures,
        label,
        index,
        "top_divider",
      );
      assertRow(
        numberField(line, "input_base"),
        activeRows,
        failures,
        label,
        index,
        "input_base",
      );
      assertRow(
        numberField(line, "bottom_divider"),
        activeRows,
        failures,
        label,
        index,
        "bottom_divider",
      );
      assertRow(numberField(line, "hint"), activeRows, failures, label, index, "hint");
      assertRow(
        numberField(line, "activity_row"),
        activeRows,
        failures,
        label,
        index,
        "activity_row",
        true,
      );
    }

    if (record.scope === "paint" && line.includes("footer_flush")) {
      const clearTop = numberField(line, "clear_top");
      const rows = numberField(line, "rows");
      if (clearTop !== null && rows !== null) {
        assertRange(
          clearTop,
          clearTop + Math.max(0, rows - 1),
          activeRows,
          failures,
          label,
          index,
          "footer_flush",
        );
      }
      assertRow(
        numberField(line, "activity_row"),
        activeRows,
        failures,
        label,
        index,
        "activity_row",
        true,
      );
    }

    if (record.scope === "paint" && line.includes("shimmer_paint")) {
      assertRow(numberField(line, "row"), activeRows, failures, label, index, "shimmer row");
    }
  }
}

function numberField(line: string, name: string): number | null {
  const match = new RegExp(`${name}=(\\d+)`).exec(line);
  return match ? parseInt(match[1]!, 10) : null;
}

function assertRow(
  row: number | null,
  rows: number | null,
  failures: string[],
  label: string,
  index: number,
  field: string,
  zeroMeansNone = false,
): void {
  if (row === null) return;
  if (zeroMeansNone && row === 0) return;
  if (row < 1) {
    failures.push(`${label}: ${field} below row 1 at trace line ${index + 1}`);
    return;
  }
  if (rows !== null && row > rows) {
    failures.push(
      `${label}: ${field} ${row} exceeds ${rows} rows at trace line ${index + 1}`,
    );
  }
}

function assertRange(
  start: number,
  end: number,
  rows: number | null,
  failures: string[],
  label: string,
  index: number,
  field: string,
): void {
  if (start < 1) {
    failures.push(`${label}: ${field} starts below row 1 at trace line ${index + 1}`);
  }
  if (end < start) {
    failures.push(`${label}: ${field} ends before it starts at trace line ${index + 1}`);
  }
  if (rows !== null && end > rows) {
    failures.push(`${label}: ${field} ends at ${end}, past ${rows} rows at trace line ${index + 1}`);
  }
}
