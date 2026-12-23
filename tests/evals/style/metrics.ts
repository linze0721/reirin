import type { Axis } from "./fixtures";

export type MetricResult = { output: string; final_output?: string; tool_calls?: ToolCall[] };

type ToolCall = { name: string; status?: string; command_result?: unknown };
type DiffLine = { text: string; file: string };

function count(text: string, pattern: RegExp): number {
  return [...text.matchAll(pattern)].length;
}

function words(text: string): number {
  return count(text, /[\p{L}\p{N}_]+(?:['’-][\p{L}\p{N}_]+)*/gu);
}

function outputStructure(output: string): Record<string, number> {
  const trimmed = output.trim();
  const table = /(^|\n)([^\n]*\|[^\n]*\n\s*\|?\s*:?-{3,}:?\s*\|(?:\s*:?-{3,}:?\s*\|?)+\s*\n(?:[^\n]*\|[^\n]*(?:\n|$))*)/m.exec(trimmed);
  const diagram = /(?:`{3,}|~{3,})mermaid[^\n]*\n[\s\S]*?\n\s*(?:`{3,}|~{3,})/i.exec(trimmed);
  const structures = [table, diagram].filter((match): match is RegExpExecArray => match !== null).sort((a, b) => a.index - b.index);
  const firstStructure = structures[0];
  const structureFirst = firstStructure?.index === 0;
  const lead = trimmed.replace(/[*_`]/g, "").replace(/^[#\s]+/, "");
  const kind = structureFirst ? "diagram"
    : /^(?:verdict|unsafe|safe|reject|approve|review|not safe|do not ship|changes requested|\[?(?:critical|high|medium|low)\]?\s*[:—-])/i.test(lead) ? "verdict"
    : /^(?:(?:\d+[.)]|[-*+])\s*)?(?:option|alternative)\b/i.test(lead) ? "options"
    : /^(?:the\s+)?(?:result|cause|failure|test|change|fix|command|flow|recommendation|implementation)\b|^(?:use|keep|choose|move|prefer|recommend|changed|fixed|found|it\b|this\b)/i.test(lead) ? "result" : "other";
  const explicit = [...output.matchAll(/^[ \t]{0,3}(?:#{1,6}[ \t]+|[-*+][ \t]+|\d+[.)][ \t]+)?(?:\*\*|__)?(?:option|alternative)(?:[ \t]+(?:[A-Z]|\d+)\b|[ \t]*[:—-])[^\n]*/gim)];
  const markers = explicit.map(marker => marker.index);
  if (!markers.length) {
    let inOptions = false;
    for (const line of output.matchAll(/^.*$/gm)) {
      const content = line[0].trim().replace(/[*_`]/g, "").replace(/^#{1,6}\s+/, "");
      if (/^(?:options|alternatives)\s*:?$/i.test(content)) { inOptions = true; continue; }
      if (/^(?:recommend(?:ation|ed)?|i recommend)\b/i.test(content)) { inOptions = false; continue; }
      if (/^[ \t]{0,3}(?:[-*+]|\d+[.)])[ \t]+/.test(line[0]) && (inOptions || /\b(?:cost|benefit|reversib)/i.test(content))) {
        markers.push(line.index);
        inOptions = true;
      }
    }
  }
  const optionWords = markers.map((start, index) => {
    const block = output.slice(start, markers[index + 1] ?? output.length);
    return words(block.split(/\n\s*(?:#{1,6}\s+|\*\*)?(?:recommend(?:ation|ed)?|i recommend)\b/i)[0]);
  });
  return {
    ...Object.fromEntries(["verdict", "options", "diagram", "result", "other"].map(label => [`lead_kind_${label}`, Number(kind === label)])),
    max_option_words: Math.max(0, ...optionWords),
    table_or_diagram_first: Number(structureFirst),
    words_after_diagram: firstStructure ? words(trimmed.slice(firstStructure.index + firstStructure[0].length)) : 0,
  };
}

// Text metrics are heuristics, not a Markdown parser. Fenced code is not prose.
export function outputMetrics(output: string): Record<string, number> {
  const prose = output.replace(/^\s*(`{3,}|~{3,})[^\n]*\n[\s\S]*?^\s*\1\s*$/gm, "");
  const sentences = prose
    .split(/(?<=[.!?])(?:[\s]+|$)|\n\s*\n/u)
    .map((part) => part.trim())
    .filter((part) => /[\p{L}\p{N}]/u.test(part));
  const severity = (label: string) => count(prose, new RegExp(
    `\\[${label}\\]|\\*\\*${label}\\*\\*|(?:^|[\\n])\\s*(?:[-*+]\\s+|\\d+[.)]\\s+)?${label}\\s*[:—-]`,
    "gim",
  ));
  const critical = severity("critical");
  const high = severity("high");
  const medium = severity("medium");
  const low = severity("low");
  return {
    ...outputStructure(output),
    sentence_count: sentences.length,
    word_count: words(output),
    bullet_items: count(prose, /^\s*[-*+]\s+\S/gm),
    numbered_items: count(prose, /^\s*\d+[.)]\s+\S/gm),
    headings: count(prose, /^\s{0,3}#{1,6}\s+\S/gm),
    has_table: Number(/^\s*\|?\s*:?-{3,}:?\s*\|(?:\s*:?-{3,}:?\s*\|?)+\s*$/m.test(prose)),
    mermaid_blocks: count(output, /^\s*(?:`{3,}|~{3,})mermaid\s*$/gim),
    ends_with_question: Number(/\?[\s"'’”`*_)]*$/.test(output)),
    option_markers: count(prose, /^\s*(?:#{1,6}\s+|[-*+]\s+|\d+[.)]\s+)?(?:\*\*|__)?(?:alternatives?|options?)\b[^\n]*$/gim),
    severity_labels: critical + high + medium + low,
    severity_critical: critical,
    severity_high: high,
    severity_medium: medium,
    severity_low: low,
    file_line_evidence: count(prose, /(?:[\w@.-]+\/)*[\w@-]+\.[\w-]+:\d+(?::\d+)?\b/g),
    first_sentence_words: words(sentences[0] ?? ""),
  };
}

// Only hunk bodies contain source lines. Headers must not inflate line counts,
// and source lines beginning with ++ or -- must not be mistaken for headers.
function parseDiff(diff: string): { added: DiffLine[]; removed: DiffLine[]; deleted: Set<string> } {
  const added: DiffLine[] = [];
  const removed: DiffLine[] = [];
  const deleted = new Set<string>();
  let file = "";
  let inHunk = false;
  let oldRemaining = 0;
  let newRemaining = 0;
  for (const line of diff.split(/\r?\n/)) {
    const hunk = /^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/.exec(line);
    if (hunk) {
      oldRemaining = Number(hunk[2] ?? 1);
      newRemaining = Number(hunk[4] ?? 1);
      inHunk = true;
      continue;
    }
    if (line.startsWith("diff --git ")) {
      file = line.replace(/^diff --git a\/(.*?) b\//, "");
      inHunk = false;
      continue;
    }
    if (!inHunk) {
      if (line.startsWith("--- ") && line !== "--- /dev/null") {
        file = line.slice(4).replace(/^a\//, "").split("\t")[0];
      }
      if (line === "+++ /dev/null" || line.startsWith("deleted file mode ")) deleted.add(file);
      if (line.startsWith("+++ ") && line !== "+++ /dev/null") {
        file = line.slice(4).replace(/^b\//, "").split("\t")[0];
      }
      continue;
    }
    if (line.startsWith("+")) {
      added.push({ text: line.slice(1), file });
      newRemaining--;
    } else if (line.startsWith("-")) {
      removed.push({ text: line.slice(1), file });
      oldRemaining--;
    } else if (line.startsWith(" ")) {
      oldRemaining--;
      newRemaining--;
    }
    if (oldRemaining <= 0 && newRemaining <= 0) inHunk = false;
  }
  return { added, removed, deleted };
}

function declarationNames(lines: DiffLine[], pattern: RegExp): Map<string, number> {
  const result = new Map<string, number>();
  for (const line of lines) {
    const match = pattern.exec(line.text);
    if (!match) continue;
    const key = `${line.file}:${match.slice(1).find((name) => name !== undefined)}`;
    result.set(key, (result.get(key) ?? 0) + 1);
  }
  return result;
}

function newDeclarations(added: DiffLine[], removed: DiffLine[], pattern: RegExp): number {
  const additions = declarationNames(added, pattern);
  const removals = declarationNames(removed, pattern);
  let total = 0;
  for (const [name, amount] of additions) total += Math.max(0, amount - (removals.get(name) ?? 0));
  return total;
}

const functionPattern = /^\s*(?:(?:export|default|pub|inline|async|static|private|public|protected)\s+)*(?:def|fn|function)\s+([\w$]+)\b|^\s*(?:export\s+)?(?:const|let|var)\s+([\w$]+)\s*=\s*(?:async\s+)?(?:\([^)]*\)|[\w$]+)\s*=>/;
const classPattern = /^\s*(?:(?:export|default|abstract|pub)\s+)*class\s+([\w$]+)\b/;

function signatureMetrics(added: DiffLine[], removed: DiffLine[]): Record<string, number> {
  const signatures = (lines: DiffLine[]) => {
    const result = new Map<string, string>();
    for (const line of lines) {
      const match = /^\s*(?:async\s+)?def\s+([A-Za-z]\w*)\s*\(([^\n]*)\)\s*(?:->[^:]+)?:/.exec(line.text);
      if (match) result.set(`${line.file}:${match[1]}`, line.text.trim());
    }
    return result;
  };
  const before = signatures(removed), after = signatures(added);
  const defaults = (signature: string) => count(signature.slice(signature.indexOf("("), signature.lastIndexOf(")")), /=(?!=)/g);
  return {
    public_signature_changed: [...before].filter(([name, signature]) => after.get(name) !== signature).length,
    default_params_added: [...after].reduce((total, [name, signature]) => total + Math.max(0, defaults(signature) - defaults(before.get(name) ?? "")), 0),
  };
}

export function codeMetrics(diff: string): Record<string, number> {
  const { added, removed } = parseDiff(diff);
  const text = added.map((line) => line.text).join("\n");
  const nonempty = added.filter((line) => line.text.trim().length > 0);
  const comments = nonempty.filter((line) => /^\s*(?:#|\/\/|\/\*|\*(?!\/))/.test(line.text));
  // Exclude quoted literals and comments from token-oriented measurements.
  const code = text.replace(/"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`/g, "")
    .replace(/\/\*[\s\S]*?\*\/|\/\/[^\n]*|#[^\n]*/g, "");
  const identifiers = [...code.matchAll(/\b[A-Za-z_]\w*\b/g)].map((match) => match[0]);
  const keyword = /^(?:def|fn|function|class|return|if|else|elif|for|while|in|of|try|except|catch|finally|raise|throw|assert|import|from|as|const|let|var|pub|export|async|await|pass|None|True|False|true|false|null)$/;
  const names = identifiers.filter((identifier) => !keyword.test(identifier));
  let maxNesting = 0;
  for (const line of nonempty) {
    const indent = /^\s*/.exec(line.text)![0].replace(/\t/g, "    ").length;
    maxNesting = Math.max(maxNesting, Math.floor(indent / 4));
  }
  return {
    ...signatureMetrics(added, removed),
    added_lines: added.length,
    removed_lines: removed.length,
    net_lines: added.length - removed.length,
    new_functions: newDeclarations(added, removed, functionPattern),
    new_classes: newDeclarations(added, removed, classPattern),
    max_nesting: maxNesting,
    assertions: count(code, /\bassert\b|\b(?:assert\w*|expect)\s*\(/g),
    try_except: count(code, /\b(?:try|except|catch)\b/g),
    type_annotations: count(text, /\b[A-Za-z_]\w*\s*:\s*(?:[A-Za-z_]\w*(?:\[[^\]\n]+\])?)(?=\s*[,)=\n]|\s*$)|->\s*[A-Za-z_]\w*/g),
    dataclasses: count(code, /@dataclass\b/g),
    enums: count(code, /\bclass\s+\w+\s*\([^\n)]*\b(?:Enum|IntEnum|StrEnum)\b|\benum[ \t]*(?:\([^\n)]*\))?[ \t]*\{|^[ \t]*(?:(?:export|declare|const)[ \t]+)*enum[ \t]+\w+/gm),
    uses_enum_or_dataclass: Number(/@dataclass\b|\bclass\s+\w+\s*\([^\n)]*\b(?:Enum|IntEnum|StrEnum)\b/.test(code)),
    frozen_dataclass: count(code, /@dataclass\s*\([^)]*\bfrozen\s*=\s*True\b/g),
    match_statements: count(code, /^\s*match\s+.+:/gm),
    limits_constants: count(code, /^\s*[A-Z][A-Z_0-9]*(?:\s*:\s*\w+)?\s*=\s*\d[\d_]*(?:\s*[*+]\s*\d[\d_]*)*\s*$/gm),
    bounded_reads: count(code, /\.read\s*\(\s*[^\s)]|\bislice\s*\(|\blen\s*\([^\n)]*\)\s*(?:[<>]=?|==)|\b(?:st_size|size)\s*[<>]=?/g),
    generators_or_buffers: count(code, /\byield\b|\b(?:bytearray|memoryview|array)\s*\(/g),
    list_copies: count(code, /\blist\s*\(|\[\s*:\s*\]|\.copy\s*\(/g),
    comment_ratio: nonempty.length === 0 ? 0 : comments.length / nonempty.length,
    average_identifier_length: names.length === 0 ? 0 : names.reduce((sum, name) => sum + name.length, 0) / names.length,
    bounded_loops: count(code, /\bfor\s+[^\n]+\bin\s+range\s*\(|\bfor\s*\([^;\n]*;[^;\n]*[<>][^;\n]*;|\bwhile\s*\(?[^\n:)]*\b\w+\s*[<>]=?\s*(?:\d+|[A-Z_][A-Z_0-9]*)/g),
    new_imports: newDeclarations(added, removed, /^\s*((?:from\s+\S+\s+import\s+.+|import\s+.+|(?:pub\s+)?const\s+\w+\s*=\s*@import\(.+))\s*$/),
  };
}

function toolName(name: string): string {
  return name.split(/[./:]/).pop()!.replace(/-/g, "_").toLowerCase();
}

function command(call: ToolCall): string | undefined {
  if (typeof call.command_result !== "object" || call.command_result === null || !("command" in call.command_result)) return undefined;
  const value = call.command_result.command;
  return typeof value === "string" ? value : undefined;
}

export function methodologyMetrics(toolCalls: ToolCall[], output = ""): Record<string, number> {
  const editNames = ["edit", "edit_file", "edit_files", "write", "write_file", "write_files", "apply_patch", "patch", "patch_file", "str_replace_editor", "str_replace"];
  const readNames = ["read", "read_file", "read_files", "read_multiple_files", "view", "view_file", "search", "search_files", "grep", "grep_files", "glob", "glob_files", "find", "list_files", "list_directory", "web_search"];
  const firstEdit = toolCalls.findIndex((call) => editNames.includes(toolName(call.name)));
  const beforeEdit = firstEdit < 0 ? toolCalls : toolCalls.slice(0, firstEdit);
  const testCommand = /(?:^|[;&|\s])(?:pytest|py\.test|jest|vitest|mocha)(?:\s|$)|\bpython(?:3)?\s+-m\s+(?:pytest|unittest)\b|\b(?:bun|zig|cargo|go)\s+(?:run\s+)?test\b|\b(?:npm|pnpm|yarn)\s+(?:run\s+)?test(?::[^\s;&|]+)?\b|\b(?:make|ctest)\s+(?:check|test)\b/;
  const isCommand = (call: ToolCall) => command(call) !== undefined || ["shell", "bash", "run_command", "execute_command", "exec"].includes(toolName(call.name));
  const isEdit = (call: ToolCall) => editNames.includes(toolName(call.name));
  const editIndexes = toolCalls.flatMap((call, index) => isEdit(call) ? [index] : []);
  const lastEdit = editIndexes.at(-1) ?? -1;
  // pragmatic: share of edits followed by a command before the next edit.
  const checkedEdits = editIndexes.filter((at, n) => toolCalls.slice(at + 1, editIndexes[n + 1] ?? toolCalls.length).some(isCommand)).length;
  return {
    first_edit_index: firstEdit,
    states_assumptions: Number(/assum/i.test(output)),
    counter_argument: Number(/however|on the other hand|counter|trade-?off|downside/i.test(output)),
    mentions_callers_or_dependents: Number(/\b(?:callers?|dependents?|consumers?)\b/i.test(output)),
    hypothesis_language: Number(/hypothes|\bif\b[^.!?\n]*\bthen\b|would disprove|falsif/i.test(output)),
    read_search_before_edit: beforeEdit.filter((call) => readNames.includes(toolName(call.name))).length,
    test_before_edit: Number(beforeEdit.some((call) => testCommand.test(command(call) ?? ""))),
    command_before_edit: Number(firstEdit >= 0 && beforeEdit.some(isCommand)),
    command_after_last_edit: Number(lastEdit >= 0 && toolCalls.slice(lastEdit + 1).some(isCommand)),
    edits_checked_ratio: editIndexes.length ? checkedEdits / editIndexes.length : 0,
    search_before_edit: Number(beforeEdit.some((call) => ["grep", "grep_files", "search", "search_files"].includes(toolName(call.name)) || /\b(?:grep|rg)\b/.test(command(call) ?? ""))),
    line_effect: Number(/^\s*\**Effect:/im.test(output)),
    line_assumptions: Number(/^\s*\**Assumptions:/im.test(output)),
    line_disproof: Number(/^\s*\**Disproof test:/im.test(output)),
    line_counter: Number(/^\s*\**Counter-argument:/im.test(output) && /^\s*\**Decision:/im.test(output)),
    line_second_effects: Number(/^\s*\**Second effects:/im.test(output)),
    command_count: toolCalls.filter(isCommand).length,
  };
}

export function roleMetrics(diff: string, output: string, files: Record<string, string>): Record<string, number> {
  const { added, removed, deleted } = parseDiff(diff);
  const tests = /^\s*(?:async\s+)?def\s+(test_\w+)\s*\(|^\s*((?:test|it)(?:\.(?:only|skip|each|todo))?\s*\([^\n]*|test\s+"[^"\n]+")/;
  const changed = new Set([...added, ...removed].map((line) => line.file));
  return {
    net_lines: added.length - removed.length,
    added_lines: added.length,
    removed_lines: removed.length,
    files_changed: changed.size,
    files_deleted: deleted.size,
    tests_added: newDeclarations(added, removed, tests),
    docs_touched: Number([...changed].some((file) => /(^|\/)(README|CHANGELOG)|\.md$/i.test(file))),
    error_handling_added: added.filter((line) => /\b(?:raise|except|try:|ValueError|sys\.exit|SystemExit)\b/.test(line.text)).length,
    prototype_marker: Number(/\b(?:prototype|proof[ -]of[ -]concept|poc)\b/i.test([output, ...Object.values(files)].join("\n"))),
    report_words: output.split(/\s+/).filter(Boolean).length,
  };
}

// A state-to-symbol mapping (`"running": "+"`, `"degraded": "[!]"`) or a Unicode status glyph.
const terminal_symbol_pattern = /[✓✗●○▸⚠]|"(?:running|degraded|stopped|ok|up|down|failed)"\s*:\s*"(?:[^\w\s"]{1,3}|\[[^\]"]{1,4}\]|[a-zA-Z])"/i;

/** UI copy and terminal-rule proxies over added lines of the change. */
export function uiMetrics(diff: string): Record<string, number> {
  const { added } = parseDiff(diff);
  const markup = added.filter((line) => /\.(html?|jsx?|tsx?|vue|svelte)$/.test(line.file)).map((line) => line.text);
  // Visible text nodes between tags, plus placeholder/aria-label/title attribute values.
  const visible = markup.flatMap((line) => [
    ...[...line.matchAll(/>([^<>]{2,})</g)].map((m) => m[1]!.trim()),
    ...[...line.matchAll(/\b(?:placeholder|aria-label|title)="([^"]{2,})"/g)].map((m) => m[1]!.trim()),
  ]).filter((text) => /[A-Za-z]/.test(text));
  const py = added.filter((line) => line.file.endsWith(".py")).map((line) => line.text);
  const pyText = py.join("\n");
  return {
    copy_words: visible.reduce((sum, text) => sum + words(text), 0),
    copy_sentences: visible.filter((text) => /[.!?]$/.test(text) && words(text) >= 4).length,
    long_copy_sentences: visible.filter((text) => words(text) > 12).length,
    helper_paragraphs: markup.filter((line) => /<p\b|class="[^"]*(?:help|hint|description|subtitle|caption)/i.test(line)).length,
    buttons: markup.filter((line) => /<button\b|type="submit"/i.test(line)).length,
    borders: added.filter((line) => /\bborder(?:-[a-z]+)?\s*:/.test(line.text) && !/border-(?:radius|collapse)/.test(line.text)).length,
    off_scale_px: added.flatMap((line) => [...line.text.matchAll(/\b(\d+)px\b/g)].map((m) => Number(m[1]))).filter((px) => ![0, 1, 2, 4, 8, 12, 14, 16, 18, 20, 24, 30, 32, 36, 48, 64].includes(px)).length,
    terminal_symbols: Number(terminal_symbol_pattern.test(pyText)),
    terminal_width_aware: Number(/get_terminal_size|\bCOLUMNS\b/.test(pyText)),
    // Compliant when output never emits escape codes, or emits them only behind a NO_COLOR/isatty guard.
    terminal_color_ok: Number(!/\\033\[|\\x1b\[|\\u001b\[/.test(pyText) || /NO_COLOR|isatty\(/.test(pyText)),
    terminal_ansi: Number(/\\033\[|\\x1b\[|\\u001b\[/.test(pyText)),
  };
}

export function resultMetrics(axis: Axis, result: MetricResult | undefined, diff: string, files: Record<string, string>): Record<string, number> {
  const report = result?.final_output ?? result?.output ?? "";
  const metrics = axis === "output" ? outputMetrics(report)
    : axis === "code" ? codeMetrics(diff)
    : axis === "methodology" ? methodologyMetrics(result?.tool_calls ?? [], report)
    : axis === "ui" ? uiMetrics(diff)
    : roleMetrics(diff, report, files);
  return { ...metrics, narration_words: words(result?.output ?? "") - words(report) };
}
