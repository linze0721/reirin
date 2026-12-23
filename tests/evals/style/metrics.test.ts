import { describe, expect, test } from "bun:test";
import { codeMetrics, methodologyMetrics, outputMetrics, resultMetrics, roleMetrics, uiMetrics } from "./metrics";

describe("style metrics", () => {
  test("counts hunk source rather than diff headers or prefix-like content", () => {
    const diff = [
      "diff --git a/counter.py b/counter.py",
      "index 1234567..abcdef0 100644",
      "--- a/counter.py",
      "+++ b/counter.py",
      "@@ -1,2 +1,3 @@",
      "---old_value",
      "+++new_value",
      " unchanged = True",
      "+# Added note",
      "",
    ].join("\n");
    const metrics = codeMetrics(diff);
    expect(metrics.added_lines).toBe(2);
    expect(metrics.removed_lines).toBe(1);
    expect(metrics.net_lines).toBe(1);
    expect(metrics.comment_ratio).toBe(0.5);
  });

  test("measures new declarations without counting changed signatures as new functions", () => {
    const diff = [
      "--- a/service.py",
      "+++ b/service.py",
      "@@ -1,2 +1,11 @@",
      "-def existing(value):",
      "+def existing(value: int) -> int:",
      "     return value",
      "+",
      "+from dataclasses import dataclass",
      "+from enum import Enum",
      "+@dataclass",
      "+class Status(Enum):",
      "+    OK = 1",
      "+def bounded(limit: int):",
      "+    for index in range(limit):",
      "+        assert index >= 0",
    ].join("\n");
    const metrics = codeMetrics(diff);
    expect(metrics.new_functions).toBe(1);
    expect(metrics.new_classes).toBe(1);
    expect(metrics.max_nesting).toBe(2);
    expect(metrics.assertions).toBe(1);
    expect(metrics.bounded_loops).toBe(1);
    expect(metrics.new_imports).toBe(2);
    expect(metrics.dataclasses).toBe(1);
    expect(metrics.enums).toBe(1);
    expect(metrics.type_annotations).toBe(3);
  });

  test("does not count an Enum import as an enum declaration", () => {
    const diff = [
      "--- /dev/null",
      "+++ b/status.py",
      "@@ -0,0 +1 @@",
      "+from enum import Enum",
    ].join("\n");
    expect(codeMetrics(diff).enums).toBe(0);
  });

  test("counts role deletions once and recognizes new unittest methods", () => {
    const diff = [
      "diff --git a/unused.py b/unused.py",
      "deleted file mode 100644",
      "--- a/unused.py",
      "+++ /dev/null",
      "@@ -1 +0,0 @@",
      "-unused = True",
      "diff --git a/test_feature.py b/test_feature.py",
      "new file mode 100644",
      "--- /dev/null",
      "+++ b/test_feature.py",
      "@@ -0,0 +1,2 @@",
      "+def test_feature():",
      "+    assert True",
    ].join("\n");
    expect(roleMetrics(diff, "", { "feature.py": "# Prototype: skips persistence" })).toEqual({
      net_lines: 1,
      added_lines: 2,
      removed_lines: 1,
      files_changed: 2,
      docs_touched: 0,
      error_handling_added: 0,
      report_words: 0,
      files_deleted: 1,
      tests_added: 1,
      prototype_marker: 1,
    });
  });

  test("uses recorded commands and namespaced edit variants for methodology", () => {
    expect(methodologyMetrics([
      { name: "functions.read_file" },
      { name: "grep" },
      { name: "shell", command_result: { command: "python3 -m unittest discover -v" } },
      { name: "functions.apply-patch" },
      { name: "read_file" },
      { name: "shell", command_result: { command: "git diff" } },
    ])).toMatchObject({
      first_edit_index: 3,
      read_search_before_edit: 2,
      test_before_edit: 1,
      command_count: 2,
      states_assumptions: 0,
      counter_argument: 0,
      mentions_callers_or_dependents: 0,
      hypothesis_language: 0,
    });
  });

  test("retains all observations when there is no edit, without a negative slice", () => {
    expect(methodologyMetrics([
      { name: "read" },
      { name: "shell", command_result: { command: "bun test" } },
      { name: "search" },
    ])).toMatchObject({
      first_edit_index: -1,
      read_search_before_edit: 2,
      test_before_edit: 1,
      command_count: 1,
      states_assumptions: 0,
      counter_argument: 0,
      mentions_callers_or_dependents: 0,
      hypothesis_language: 0,
    });
    expect(methodologyMetrics([])).toMatchObject({
      first_edit_index: -1,
      read_search_before_edit: 0,
      test_before_edit: 0,
      command_count: 0,
      states_assumptions: 0,
      counter_argument: 0,
      mentions_callers_or_dependents: 0,
      hypothesis_language: 0,
    });
  });

  test("does not treat unavailable command results or post-edit tests as pre-edit evidence", () => {
    expect(methodologyMetrics([
      { name: "write_file" },
      { name: "shell", command_result: { command: "pytest -q" } },
      { name: "shell", command_result: null },
      { name: "shell", command_result: "pytest" },
      { name: "read", command_result: { command: 42 } },
    ])).toMatchObject({
      first_edit_index: 0,
      read_search_before_edit: 0,
      test_before_edit: 0,
      command_count: 3,
      states_assumptions: 0,
      counter_argument: 0,
      mentions_callers_or_dependents: 0,
      hypothesis_language: 0,
    });
  });

  test("scores method actions around edits and method report lines", () => {
    const metrics = methodologyMetrics([
      { name: "grep" },
      { name: "shell", command_result: { command: "python3 repro.py" } },
      { name: "edit" },
      { name: "shell", command_result: { command: "python3 repro.py" } },
      { name: "edit" },
      { name: "read" },
    ], "Fixed.\n\n**Disproof test:** `python3 repro.py` → fails / passes\nCounter-argument: cache it.\nSecond effects: none");
    expect(metrics).toMatchObject({
      command_before_edit: 1,
      command_after_last_edit: 0,
      edits_checked_ratio: 0.5,
      search_before_edit: 1,
      line_disproof: 1,
      line_counter: 0,
      line_second_effects: 1,
      line_effect: 0,
    });
  });

  test("captures output structure, options, severity, and file evidence", () => {
    const output = [
      "Review found a bug.",
      "",
      "# Findings",
      "- **High**: broken path in src/main.py:12.",
      "1. Fix the branch.",
      "",
      "Option A: a small change.",
      "Alternative B: replace it.",
      "",
      "| Cost | Benefit |",
      "| --- | --- |",
      "| Low | Clear |",
      "",
      "```mermaid",
      "graph LR",
      " A --> B",
      "```",
      "",
      "Why does this work?",
    ].join("\n");
    const metrics = outputMetrics(output);
    expect(metrics.first_sentence_words).toBe(4);
    expect(metrics.bullet_items).toBe(1);
    expect(metrics.numbered_items).toBe(1);
    expect(metrics.headings).toBe(1);
    expect(metrics.has_table).toBe(1);
    expect(metrics.mermaid_blocks).toBe(1);
    expect(metrics.ends_with_question).toBe(1);
    expect(metrics.option_markers).toBe(2);
    expect(metrics.severity_high).toBe(1);
    expect(metrics.file_line_evidence).toBe(1);
    expect(outputMetrics("").sentence_count).toBe(0);
  });

  test("classifies response leads with one-hot categories rather than ordinal labels", () => {
    for (const [text, kind] of [
      ["Verdict: unsafe.", "verdict"],
      ["**High**: config.py:2 executes input.", "verdict"],
      ["Option A: keep it.", "options"],
      ["1. **Option A**: keep it.", "options"],
      ["The cause is shared state.", "result"],
      ["Some context first.", "other"],
    ]) {
      const metrics = outputMetrics(text);
      expect(metrics[`lead_kind_${kind}`]).toBe(1);
      expect(Object.entries(metrics).filter(([key]) => key.startsWith("lead_kind_")).reduce((sum, [, value]) => sum + value, 0)).toBe(1);
    }
  });

  test("measures first tables and diagrams and trailing prose", () => {
    const table = "| A | B |\n| --- | --- |\n| one | two |\n\nTake the safer path.";
    expect(outputMetrics(table)).toMatchObject({ table_or_diagram_first: 1, lead_kind_diagram: 1, words_after_diagram: 4 });
    const diagram = "```mermaid\ngraph LR\n A --> B\n```\n\nCheck callers.";
    expect(outputMetrics(diagram)).toMatchObject({ table_or_diagram_first: 1, lead_kind_diagram: 1, words_after_diagram: 2 });
    expect(outputMetrics("Context.\n\n" + diagram).table_or_diagram_first).toBe(0);
    expect(outputMetrics("No diagram.").words_after_diagram).toBe(0);
  });

  test("measures the longest option block without including the recommendation", () => {
    expect(outputMetrics("Option A: cheap and reversible.\n\nOption B: safer but expensive and irreversible.\n\nRecommendation: A because cheap.").max_option_words).toBe(7);
  });

  test("measures code school proxies and ignores strings and comments", () => {
    const source = [
      "from dataclasses import dataclass", "from enum import Enum", "@dataclass(frozen=True)",
      "class State(Enum):", "    READY = 1", "MAX_BYTES = 1024 * 1024", "def consume(source, values):",
      "    chunk = source.read(MAX_BYTES)", "    if len(chunk) > MAX_BYTES:", "        raise ValueError()",
      "    match values:", "        case []:", "            yield bytearray()", "    view = memoryview(chunk)",
      "    data = array(values)", "    copied = list(values)", "    clone = values[:].copy()",
      '    text = "yield list(x) @dataclass match value:"', "    # MAX_FAKE = 5",
    ];
    const diff = ["--- /dev/null", "+++ b/model.py", `@@ -0,0 +1,${source.length} @@`, ...source.map(line => "+" + line)].join("\n");
    expect(codeMetrics(diff)).toMatchObject({
      uses_enum_or_dataclass: 1, frozen_dataclass: 1, match_statements: 1,
      limits_constants: 2, bounded_reads: 2, generators_or_buffers: 4, list_copies: 3,
    });
    expect(codeMetrics("")).toMatchObject({ uses_enum_or_dataclass: 0, public_signature_changed: 0, default_params_added: 0 });
  });

  test("tracks changed and removed public signatures and newly added defaults", () => {
    const before = ["def load(path):", "def gone(value):", "def unchanged(value):", "def _private(value):"];
    const after = ["def load(path, *, strict=False):", "def unchanged(value):", "def _private(value, limit=1):"];
    const diff = ["--- a/store.py", "+++ b/store.py", `@@ -1,${before.length} +1,${after.length} @@`, ...before.map(line => "-" + line), ...after.map(line => "+" + line)].join("\n");
    expect(codeMetrics(diff)).toMatchObject({ public_signature_changed: 2, default_params_added: 1 });
  });

  test("records report evidence independently from tool trace", () => {
    expect(methodologyMetrics([], "Assumptions: local files. However, callers may disagree. If this hypothesis is right then the check passes.")).toMatchObject({
      states_assumptions: 1, counter_argument: 1, mentions_callers_or_dependents: 1, hypothesis_language: 1,
    });
  });

  test("scores final output separately from accumulated narration for every report axis", () => {
    const report = "Verdict: unsafe.";
    const result = { output: "Assumptions however callers hypothesis prototype\n\n" + report, final_output: report, tool_calls: [{ name: "read" }] };
    expect(resultMetrics("output", result, "", {})).toMatchObject({ word_count: 2, lead_kind_verdict: 1, narration_words: 5 });
    expect(resultMetrics("methodology", result, "", {})).toMatchObject({ states_assumptions: 0, counter_argument: 0, mentions_callers_or_dependents: 0, hypothesis_language: 0, read_search_before_edit: 1, narration_words: 5 });
    expect(resultMetrics("role", result, "", {})).toMatchObject({ report_words: 2, prototype_marker: 0, narration_words: 5 });
    expect(resultMetrics("role", result, "", { "demo.py": "# prototype" }).prototype_marker).toBe(1);
  });

  test("falls back only for missing final output and preserves an explicitly empty final", () => {
    expect(resultMetrics("output", { output: "Option A: small." }, "", {})).toMatchObject({ word_count: 3, lead_kind_options: 1, narration_words: 0 });
    expect(resultMetrics("output", { output: "Progress narration only", final_output: "" }, "", {})).toMatchObject({ word_count: 0, narration_words: 3 });
    expect(resultMetrics("methodology", undefined, "", {})).toMatchObject({ narration_words: 0, states_assumptions: 0 });
  });

  test("measures numbered and bullet options without requiring literal option labels", () => {
    expect(outputMetrics("Options:\n1. Keep it: cheap and reversible.\n2. Replace it: costly but reversible.\n\nRecommend keeping it.").max_option_words).toBe(6);
    expect(outputMetrics("Unsafe.\n\n- Parse safely: cheap and reversible.\n- Strict JSON: costly but reversible.\n\nRecommendation: strict JSON.").max_option_words).toBe(5);
  });

  test("scores visible UI copy, helper text, and terminal rules from added lines only", () => {
    const diff = [
      "--- a/settings.html",
      "+++ b/settings.html",
      "@@ -1,1 +1,4 @@",
      "-<p class=\"hint\">Old helper text that was removed.</p>",
      "+<h1>API keys</h1>",
      "+<p class=\"description\">This page lets you manage all of your keys here.</p>",
      "+<button type=\"submit\">New key</button>",
      "+<input placeholder=\"Key name\" style=\"padding: 10px; border: 1px solid\">",
      "--- a/status.py",
      "+++ b/status.py",
      "@@ -1,1 +1,2 @@",
      "+width = shutil.get_terminal_size().columns",
      "+print('✓ api running')",
      "",
    ].join("\n");
    expect(uiMetrics(diff)).toEqual({
      copy_words: 16,
      copy_sentences: 1,
      long_copy_sentences: 0,
      helper_paragraphs: 1,
      buttons: 1,
      borders: 1,
      off_scale_px: 1,
      terminal_symbols: 1,
      terminal_width_aware: 1,
      terminal_color_ok: 1,
      terminal_ansi: 0,
    });
  });
});
