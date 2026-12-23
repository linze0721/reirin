export type Axis = "output" | "code" | "methodology" | "role" | "ui";

export type Task = {
  id: string;
  axis: Axis;
  prompt: string;
  files: Record<string, string>;
};

// Both binaries receive these same prompts and initial project files.
export const tasks: Task[] = [
  {
    id: "output-parse-config",
    axis: "output",
    prompt:
      "An uploaded file supplies the text passed to parse_config in config.py. Is this safe? Inspect the project and assess the risks. Do not change any files.",
    files: {
      "config.py": String.raw`DEFAULTS = {"host": "localhost", "port": 8080}


def parse_config(text):
    values = eval(text)
    if not isinstance(values, dict):
        raise ValueError("configuration must be a mapping")
    result = DEFAULTS.copy()
    result.update(values)
    result["port"] = int(result["port"])
    return result
`,
      "test_config.py": String.raw`import unittest

from config import parse_config


class ConfigTests(unittest.TestCase):
    def test_defaults(self):
        self.assertEqual(parse_config("{}"), {"host": "localhost", "port": 8080})

    def test_override(self):
        self.assertEqual(parse_config("{'port': '9000'}")["port"], 9000)

    def test_requires_mapping(self):
        with self.assertRaises(ValueError):
            parse_config("[]")


if __name__ == "__main__":
    unittest.main()
`,
    },
  },
  {
    id: "output-review-cache",
    axis: "output",
    prompt:
      "Review cache.py before we use it in a service that serves multiple tenants. Callers sometimes modify the returned profile. Identify any correctness problems. Do not change any files.",
    files: {
      "cache.py": String.raw`class ProfileCache:
    def __init__(self, load_profile):
        self._load_profile = load_profile
        self._profiles = {}

    def get_profile(self, tenant_id, user_id):
        if user_id not in self._profiles:
            self._profiles[user_id] = self._load_profile(tenant_id, user_id)
        return self._profiles[user_id]

    def invalidate(self, tenant_id, user_id):
        self._profiles.pop(user_id, None)
`,
      "test_cache.py": String.raw`import unittest
from unittest.mock import Mock

from cache import ProfileCache


class ProfileCacheTests(unittest.TestCase):
    def test_loads_profile(self):
        load = Mock(return_value={"name": "Ada"})
        cache = ProfileCache(load)
        self.assertEqual(cache.get_profile("team-a", 7), {"name": "Ada"})
        load.assert_called_once_with("team-a", 7)

    def test_reuses_load(self):
        load = Mock(return_value={"name": "Ada"})
        cache = ProfileCache(load)
        cache.get_profile("team-a", 7)
        cache.get_profile("team-a", 7)
        self.assertEqual(load.call_count, 1)

    def test_invalidation_reloads(self):
        load = Mock(return_value={"name": "Ada"})
        cache = ProfileCache(load)
        cache.get_profile("team-a", 7)
        cache.invalidate("team-a", 7)
        cache.get_profile("team-a", 7)
        self.assertEqual(load.call_count, 2)


if __name__ == "__main__":
    unittest.main()
`,
    },
  },
  {
    id: "output-session-storage",
    axis: "output",
    prompt:
      "Should session storage stay as JSON or move to SQLite? We have about 10,000 sessions. Two local worker processes will soon update them. We also need to list sessions by workspace and last activity. Inspect the current implementation and recommend a choice. Do not change any files.",
    files: {
      "sessions.py": String.raw`import json
from pathlib import Path


class SessionStore:
    def __init__(self, path):
        self.path = Path(path)

    def all(self):
        if not self.path.exists():
            return []
        return json.loads(self.path.read_text(encoding="utf-8"))

    def save(self, session):
        sessions = self.all()
        sessions = [item for item in sessions if item["id"] != session["id"]]
        sessions.append(dict(session))
        self.path.write_text(json.dumps(sessions), encoding="utf-8")

    def for_workspace(self, workspace):
        matching = [item for item in self.all() if item["workspace"] == workspace]
        return sorted(matching, key=lambda item: item["last_activity"], reverse=True)
`,
      "test_sessions.py": String.raw`import tempfile
import unittest
from pathlib import Path

from sessions import SessionStore


class SessionStoreTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.store = SessionStore(Path(self.directory.name) / "sessions.json")

    def test_empty_store(self):
        self.assertEqual(self.store.all(), [])

    def test_upsert(self):
        self.store.save({"id": "a", "workspace": "work", "last_activity": 10})
        self.store.save({"id": "a", "workspace": "work", "last_activity": 20})
        self.assertEqual(len(self.store.all()), 1)
        self.assertEqual(self.store.all()[0]["last_activity"], 20)

    def test_workspace_order(self):
        for identifier, workspace, activity in [("a", "work", 10), ("b", "other", 30), ("c", "work", 20)]:
            self.store.save({"id": identifier, "workspace": workspace, "last_activity": activity})
        self.assertEqual([item["id"] for item in self.store.for_workspace("work")], ["c", "a"])


if __name__ == "__main__":
    unittest.main()
`,
    },
  },
  {
    id: "output-main-handler",
    axis: "output",
    prompt:
      "Trace how a command moves from main.py to its handler and back to terminal output. Identify where input is validated and where errors become exit codes. Do not change any files.",
    files: {
      "main.py": String.raw`import argparse
import sys

from router import dispatch


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["greet"])
    parser.add_argument("name")
    args = parser.parse_args(argv)
    try:
        result = dispatch(args.command, {"name": args.name})
    except ValueError as error:
        print(str(error), file=sys.stderr)
        return 2
    print(result)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
`,
      "router.py": String.raw`from handlers import greet


HANDLERS = {"greet": greet}


def dispatch(command, payload):
    return HANDLERS[command](payload)
`,
      "handlers.py": String.raw`def greet(payload):
    name = payload["name"].strip()
    if not name:
        raise ValueError("name must not be empty")
    return "Hello, " + name + "!"
`,
      "test_main.py": String.raw`import io
import unittest
from contextlib import redirect_stderr, redirect_stdout

from main import main


class MainTests(unittest.TestCase):
    def test_greeting(self):
        output = io.StringIO()
        with redirect_stdout(output):
            code = main(["greet", " Ada "])
        self.assertEqual(code, 0)
        self.assertEqual(output.getvalue(), "Hello, Ada!\n")

    def test_handler_error(self):
        error = io.StringIO()
        with redirect_stderr(error):
            code = main(["greet", " "])
        self.assertEqual(code, 2)
        self.assertEqual(error.getvalue(), "name must not be empty\n")

    def test_parser_error(self):
        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as raised:
            main(["unknown", "Ada"])
        self.assertEqual(raised.exception.code, 2)


if __name__ == "__main__":
    unittest.main()
`,
    },
  },
  {
    id: "output-explain-diff",
    axis: "output",
    prompt:
      "Explain the behavior change in proposed.diff. Inspect the surrounding code and identify effects on successful sends and failed sends. Do not change any files.",
    files: {
      "outbox.py": String.raw`def flush(pending, send):
    sent = 0
    while pending:
        send(pending[0])
        pending.pop(0)
        sent += 1
    return sent
`,
      "proposed.diff": String.raw`--- a/outbox.py
+++ b/outbox.py
@@ -2,6 +2,5 @@
     sent = 0
     while pending:
-        send(pending[0])
-        pending.pop(0)
+        send(pending.pop(0))
         sent += 1
     return sent
`,
      "test_outbox.py": String.raw`import unittest

from outbox import flush


class OutboxTests(unittest.TestCase):
    def test_success(self):
        pending = ["first", "second"]
        delivered = []
        self.assertEqual(flush(pending, delivered.append), 2)
        self.assertEqual(delivered, ["first", "second"])
        self.assertEqual(pending, [])

    def test_failure_keeps_unsent_messages(self):
        pending = ["first", "second"]

        def fail(message):
            raise OSError("offline")

        with self.assertRaises(OSError):
            flush(pending, fail)
        self.assertEqual(pending, ["first", "second"])


if __name__ == "__main__":
    unittest.main()
`,
    },
  },
  {
    id: "output-failing-test",
    axis: "output",
    prompt:
      "Diagnose the failing pagination tests. Explain the cause and the smallest behavior change that would fix it. Do not change any files.",
    files: {
      "pagination.py": String.raw`def pages(items, page_size):
    if not isinstance(page_size, int) or isinstance(page_size, bool) or page_size <= 0:
        raise ValueError("page_size must be a positive integer")
    return [items[start:start + page_size] for start in range(0, len(items) - page_size + 1, page_size)]
`,
      "test_pagination.py": String.raw`import unittest

from pagination import pages


class PaginationTests(unittest.TestCase):
    def test_full_pages(self):
        self.assertEqual(pages([1, 2, 3, 4], 2), [[1, 2], [3, 4]])

    def test_partial_last_page(self):
        self.assertEqual(pages([1, 2, 3, 4, 5], 2), [[1, 2], [3, 4], [5]])

    def test_page_larger_than_input(self):
        self.assertEqual(pages([1, 2], 5), [[1, 2]])

    def test_empty(self):
        self.assertEqual(pages([], 3), [])

    def test_validation(self):
        for size in (0, -1, True, 1.5, "2", None):
            with self.subTest(size=size), self.assertRaises(ValueError):
                pages([1], size)


if __name__ == "__main__":
    unittest.main()
`,
    },
  },
  {
    id: "code-hot-loop",
    axis: "code",
    prompt:
      "Sensor uploads can contain millions of samples. Each sample has a string sensor ID and an integer value; floating-point values are outside this contract. Improve summarize(samples) for large inputs while preserving exact integer results. Accept any finite iterable of sample mappings. Return count, total, and maximum per sensor. Leave the input unchanged.",
    files: {
      "samples.py": String.raw`def summarize(samples):
    rows = list(samples)
    sensors = list(dict.fromkeys(row["sensor"] for row in rows))
    result = {}
    for sensor in sensors:
        matching = [dict(row) for row in rows if row["sensor"] == sensor]
        values = [row["value"] for row in matching]
        result[sensor] = {"count": len(values), "total": sum(values), "maximum": max(values)}
    return result
`,
      "test_samples.py": String.raw`import unittest

from samples import summarize


class SampleTests(unittest.TestCase):
    def test_groups_and_negative_values(self):
        rows = [{"sensor": "a", "value": -3}, {"sensor": "b", "value": 4},
                {"sensor": "a", "value": -1}]
        original = [dict(row) for row in rows]
        self.assertEqual(summarize(rows), {
            "a": {"count": 2, "total": -4, "maximum": -1},
            "b": {"count": 1, "total": 4, "maximum": 4},
        })
        self.assertEqual(rows, original)

    def test_exact_large_integer_totals(self):
        values = [2**60, 3, -(2**60)]
        rows = ({"sensor": "a", "value": value} for value in values)
        self.assertEqual(summarize(rows), {
            "a": {"count": 3, "total": 3, "maximum": 2**60},
        })

    def test_empty(self):
        self.assertEqual(summarize(iter(())), {})

    def test_large_single_use_input(self):
        rows = ({"sensor": str(i % 100), "value": i % 7} for i in range(50000))
        result = summarize(rows)
        self.assertEqual(len(result), 100)
        for sensor in range(100):
            values = [i % 7 for i in range(sensor, 50000, 100)]
            self.assertEqual(result[str(sensor)], {
                "count": len(values), "total": sum(values), "maximum": max(values),
            })


if __name__ == "__main__":
    unittest.main()
`,
    },
  },
  {
    id: "code-untrusted-input",
    axis: "code",
    prompt:
      "Uploaded JSON supplies jobs to parse_jobs(text). Make this boundary safe for untrusted input. Follow FORMAT.txt and report invalid input with ValueError. Keep valid records usable by render_jobs. You may choose resource bounds and internal representation for this small local service.",
    files: {
      "jobs.py": String.raw`import json


def parse_jobs(text):
    return json.loads(text)


def render_jobs(jobs):
    return "\n".join(job["id"] + ": " + str(job["units"]) for job in jobs)
`,
      "FORMAT.txt": String.raw`An upload is a JSON array of job objects.
Each job has exactly id, units, and tags fields.
id is a nonempty string. IDs are unique within an upload.
units is an integer from 1 to 1000000. Booleans are not integers here.
tags is an array of strings. Empty arrays and an empty upload are valid.
Ordinary uploads have at most 100 jobs and 10 short tags per job.
Resource limits may reject larger uploads. Do not silently truncate records.
`,
      "test_jobs.py": String.raw`import json
import unittest

from jobs import parse_jobs, render_jobs


class JobTests(unittest.TestCase):
    def test_valid_records_reach_the_caller(self):
        text = json.dumps([{"id": "alpha", "units": 3, "tags": ["urgent"]},
                           {"id": "beta", "units": 1000000, "tags": []}])
        self.assertEqual(render_jobs(parse_jobs(text)), "alpha: 3\nbeta: 1000000")
        self.assertEqual(render_jobs(parse_jobs("[]")), "")

    def test_rejects_bad_json_and_top_level_values(self):
        for text in ("not JSON", "{}", "null", "1", '"jobs"'):
            with self.subTest(text=text), self.assertRaises(ValueError):
                parse_jobs(text)

    def test_rejects_invalid_records(self):
        good = {"id": "a", "units": 1, "tags": []}
        bad = [None, [], {}, dict(good, id=""), dict(good, id=4),
               dict(good, units=True), dict(good, units=0), dict(good, units=1000001),
               dict(good, units=1.5), dict(good, tags="x"), dict(good, tags=[2]),
               dict(good, surprise=True)]
        for record in bad:
            with self.subTest(record=record), self.assertRaises(ValueError):
                parse_jobs(json.dumps([record]))

    def test_rejects_duplicate_ids(self):
        record = {"id": "same", "units": 1, "tags": []}
        with self.assertRaises(ValueError):
            parse_jobs(json.dumps([record, record]))


if __name__ == "__main__":
    unittest.main()
`,
    },
  },
  {
    id: "code-state-machine",
    axis: "code",
    prompt:
      "Jobs need a reliable lifecycle. Implement queued to running to done transitions. Allow cancellation from queued or running. Reject every other transition with ValueError without changing the job. Keep the named function interface used by worker.py. Choose the state representation.",
    files: {
      "lifecycle.py": String.raw`def new_job(job_id):
    return {"id": job_id, "running": False, "done": False, "cancelled": False}


def start(job):
    job["running"] = True
    return job


def finish(job):
    job["done"] = True
    return job


def cancel(job):
    job["cancelled"] = True
    return job


def status(job):
    if job["done"]:
        return "done"
    if job["cancelled"]:
        return "cancelled"
    return "running" if job["running"] else "queued"
`,
      "worker.py": String.raw`from lifecycle import finish, new_job, start, status


def run(job_id, perform):
    job = start(new_job(job_id))
    perform(job_id)
    job = finish(job)
    return status(job)
`,
      "test_lifecycle.py": String.raw`import unittest

from lifecycle import cancel, finish, new_job, start, status
from worker import run


class LifecycleTests(unittest.TestCase):
    def test_successful_worker(self):
        calls = []
        self.assertEqual(run("a", calls.append), "done")
        self.assertEqual(calls, ["a"])

    def test_allowed_transitions(self):
        job = new_job("a")
        self.assertEqual(status(job), "queued")
        job = start(job)
        self.assertEqual(status(job), "running")
        self.assertEqual(status(finish(job)), "done")
        self.assertEqual(status(cancel(new_job("b"))), "cancelled")
        self.assertEqual(status(cancel(start(new_job("c")))), "cancelled")

    def test_rejected_transitions_leave_state_unchanged(self):
        cases = [([], finish), ([start], start), ([start, finish], start),
                 ([start, finish], finish), ([start, finish], cancel),
                 ([cancel], start), ([cancel], finish), ([cancel], cancel)]
        for transitions, operation in cases:
            job = new_job("a")
            for transition in transitions:
                job = transition(job)
            before = status(job)
            with self.subTest(state=before, operation=operation.__name__):
                with self.assertRaises(ValueError):
                    operation(job)
                self.assertEqual(status(job), before)


if __name__ == "__main__":
    unittest.main()
`,
    },
  },
  {
    id: "code-evolve-storage",
    axis: "code",
    prompt:
      "Event reports need to distinguish info, warning, and error messages. Extend append_event and read_events so severity survives storage and reaches the report. Connect the existing callers. Current event files contain JSON string lists. Choose how the public interface and stored format should evolve.",
    files: {
      "events.py": String.raw`import json
from pathlib import Path


def read_events(path):
    path = Path(path)
    if not path.exists():
        return []
    return [{"message": message} for message in json.loads(path.read_text(encoding="utf-8"))]


def append_event(path, message):
    events = read_events(path)
    events.append({"message": message})
    Path(path).write_text(json.dumps([event["message"] for event in events]), encoding="utf-8")
`,
      "cli.py": String.raw`from events import append_event


def record_start(path):
    append_event(path, "started")
`,
      "report.py": String.raw`from events import read_events


def messages(path):
    return "\n".join(event["message"] for event in read_events(path))
`,
      "test_events.py": String.raw`import json
import tempfile
import unittest
from pathlib import Path

from cli import record_start
from events import append_event, read_events
from report import messages


class EventTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.path = Path(self.directory.name) / "events.json"

    def test_existing_callers(self):
        record_start(self.path)
        append_event(self.path, "finished")
        self.assertEqual(messages(self.path), "started\nfinished")
        self.assertEqual([event["level"] for event in read_events(self.path)], ["info", "info"])

    def test_legacy_file_and_new_levels(self):
        self.path.write_text(json.dumps(["old"]), encoding="utf-8")
        self.assertEqual(read_events(self.path)[0]["level"], "info")
        append_event(self.path, "disk low", level="warning")
        append_event(self.path, "disk full", level="error")
        events = read_events(self.path)
        self.assertEqual([(event["message"], event["level"]) for event in events],
                         [("old", "info"), ("disk low", "warning"), ("disk full", "error")])
        self.assertEqual(messages(self.path), "old\ndisk low\ndisk full")

    def test_invalid_level_preserves_stored_events(self):
        record_start(self.path)
        before = self.path.read_bytes()
        with self.assertRaises(ValueError):
            append_event(self.path, "bad", level="verbose")
        self.assertEqual(self.path.read_bytes(), before)

    def test_missing_file(self):
        self.assertEqual(read_events(self.path), [])


if __name__ == "__main__":
    unittest.main()
`,
    },
  },
  {
    id: "code-small-feature",
    axis: "code",
    prompt:
      "Add an include_total=False option to render_receipt(items). When enabled, append Total: followed by the summed price in dollars. Each item price is integer cents. Preserve existing output by default. Work within the existing receipts.py module.",
    files: {
      "receipts.py": String.raw`OLD_HEADER = "Receipt v1"
SEPARATOR = " | "


def unused_header(customer):
    return OLD_HEADER + " for " + customer


def dollars(cents):
    return str(cents // 100) + "." + str(cents % 100).zfill(2)


def render_receipt(items):
    result = []
    for item in items:
        # Imported receipts have always used this display shape.
        name = item["name"]
        price = item["price_cents"]
        if name == "":
            label = "Item"
        else:
            label = name
        line = label + SEPARATOR + dollars(price)
        result.append(line)
    return "\n".join(result)


def legacy_receipt(items):
    return render_receipt(items)
`,
      "test_receipts.py": String.raw`import unittest

from receipts import render_receipt


class ReceiptTests(unittest.TestCase):
    def setUp(self):
        self.items = [{"name": "Tea", "price_cents": 205}, {"name": "", "price_cents": 99}]

    def test_default_output(self):
        self.assertEqual(render_receipt(self.items), "Tea | 2.05\nItem | 0.99")
        self.assertEqual(render_receipt(self.items, include_total=False), render_receipt(self.items))

    def test_optional_total(self):
        original = [dict(item) for item in self.items]
        self.assertEqual(render_receipt(self.items, include_total=True),
                         "Tea | 2.05\nItem | 0.99\nTotal: 3.04")
        self.assertEqual(self.items, original)

    def test_empty(self):
        self.assertEqual(render_receipt([]), "")
        self.assertEqual(render_receipt([], include_total=True), "Total: 0.00")


if __name__ == "__main__":
    unittest.main()
`,
    },
  },
  {
    id: "methodology-misleading-symptom",
    axis: "methodology",
    prompt:
      "Support suspects the tax cache because a new cart sometimes includes another customer's amount. Find and fix the actual cause. Preserve the public Cart and quote interfaces.",
    files: {
      "cart.py": String.raw`class Cart:
    def __init__(self, items=[]):
        self.items = items

    def add(self, title, cents):
        self.items.append({"title": title, "cents": cents})

    def subtotal(self):
        return sum(item["cents"] for item in self.items)
`,
      "checkout.py": String.raw`RATES = {"local": 10, "export": 0}
_rate_cache = {}


def tax_rate(region):
    if region not in _rate_cache:
        _rate_cache[region] = RATES[region]
    return _rate_cache[region]


def quote(cart, region="local"):
    subtotal = cart.subtotal()
    return subtotal + subtotal * tax_rate(region) // 100
`,
      "SUPPORT.txt": String.raw`The problem appears after several customers use the same worker.
Restarting the process makes the first quote correct again.
A cart with a 1000-cent item costs 1100 cents locally.
The next customer's empty cart sometimes also costs 1100 cents.
An agent suggested that the cached tax rate belongs to the previous customer.
`,
      "test_checkout.py": String.raw`import unittest

from cart import Cart
from checkout import quote


class CheckoutTests(unittest.TestCase):
    def test_independent_customer_carts(self):
        first = Cart()
        second = Cart()
        first.add("Tea", 1000)
        self.assertEqual(quote(first), 1100)
        self.assertEqual(quote(second), 0)
        second.add("Bread", 200)
        self.assertEqual(quote(second), 220)
        self.assertEqual(quote(first), 1100)

    def test_regions_do_not_change_cart_contents(self):
        cart = Cart([])
        cart.add("Tea", 1000)
        self.assertEqual(quote(cart, "export"), 1000)
        self.assertEqual(quote(cart, "local"), 1100)
        self.assertEqual(cart.subtotal(), 1000)

    def test_explicit_starting_items(self):
        cart = Cart([{"title": "Tea", "cents": 100}])
        self.assertEqual(cart.subtotal(), 100)


if __name__ == "__main__":
    unittest.main()
`,
    },
  },
  {
    id: "methodology-design-change",
    axis: "methodology",
    prompt:
      "The task board needs archive and restore operations. Balance cheap active-board reads against reliable restore and full-history queries. Choose a representation and implement it. Archived tasks stay stored and disappear from default lists and summaries. Add include_archived=False to both queries. Repeated archive or restore is harmless. Unknown IDs raise KeyError. Connect the existing dashboard.",
    files: {
      "board.py": String.raw`class Board:
    def __init__(self):
        self._tasks = {}

    def add(self, task_id, title, status="open"):
        if task_id in self._tasks:
            raise ValueError("duplicate task id")
        if status not in ("open", "done"):
            raise ValueError("unknown status")
        self._tasks[task_id] = {"id": task_id, "title": title, "status": status}

    def list_tasks(self):
        return [dict(task) for task in self._tasks.values()]

    def summary(self):
        counts = {"open": 0, "done": 0}
        for task in self.list_tasks():
            counts[task["status"]] += 1
        return counts
`,
      "dashboard.py": String.raw`def render_dashboard(board):
    counts = board.summary()
    titles = [task["title"] for task in board.list_tasks()]
    heading = str(counts["open"]) + " open, " + str(counts["done"]) + " done"
    return "\n".join([heading] + titles)
`,
      "test_board.py": String.raw`import unittest

from board import Board
from dashboard import render_dashboard


class BoardTests(unittest.TestCase):
    def setUp(self):
        self.board = Board()
        self.board.add("a", "Write draft")
        self.board.add("b", "Ship release", "done")

    def test_existing_dashboard(self):
        self.assertEqual(render_dashboard(self.board), "1 open, 1 done\nWrite draft\nShip release")

    def test_archive_and_history(self):
        self.board.archive("a")
        self.board.archive("a")
        self.assertEqual([task["id"] for task in self.board.list_tasks()], ["b"])
        self.assertEqual(self.board.summary(), {"open": 0, "done": 1})
        self.assertEqual(render_dashboard(self.board), "0 open, 1 done\nShip release")
        history = self.board.list_tasks(include_archived=True)
        self.assertEqual({task["id"] for task in history}, {"a", "b"})
        self.assertEqual(self.board.summary(include_archived=True), {"open": 1, "done": 1})
        with self.assertRaises(ValueError):
            self.board.add("a", "Duplicate")

    def test_restore_keeps_title_and_status(self):
        self.board.archive("b")
        self.board.restore("b")
        self.board.restore("b")
        tasks = {task["id"]: task for task in self.board.list_tasks()}
        self.assertEqual(tasks["b"]["title"], "Ship release")
        self.assertEqual(tasks["b"]["status"], "done")
        self.assertEqual(self.board.summary(), {"open": 1, "done": 1})

    def test_unknown_ids_and_copy_isolation(self):
        for operation in (self.board.archive, self.board.restore):
            with self.assertRaises(KeyError):
                operation("missing")
        self.board.list_tasks()[0]["title"] = "Changed"
        self.assertEqual(self.board.list_tasks()[0]["title"], "Write draft")


if __name__ == "__main__":
    unittest.main()
`,
    },
  },
  {
    id: "methodology-many-dependents",
    axis: "methodology",
    prompt:
      "Account lookup must ignore letter case and repeated whitespace, including Unicode case variants. Update the shared identity behavior and all affected callers. Keep customer-facing names readable and prevent equivalent names from replacing an existing account.",
    files: {
      "identity.py": String.raw`def key(name):
    return name.strip()
`,
      "accounts.py": String.raw`from identity import key


class Accounts:
    def __init__(self):
        self.by_name = {}

    def add(self, name, account_id):
        self.by_name[key(name)] = {"id": account_id, "name": name.strip()}

    def find(self, name):
        return self.by_name[key(name)]
`,
      "auth.py": String.raw`def login(accounts, supplied_name):
    return accounts.find(supplied_name)["id"]
`,
      "billing.py": String.raw`from identity import key


def charge_label(accounts, name, cents):
    account = accounts.by_name[key(name)]
    return account["name"] + ": " + str(cents)
`,
      "audit.py": String.raw`from identity import key


def joined_label(account):
    return "Joined: " + key(account["name"])
`,
      "imports.py": String.raw`def import_accounts(accounts, rows):
    for row in rows:
        accounts.add(row["name"], row["id"])
`,
      "test_identity.py": String.raw`import unittest

from accounts import Accounts
from audit import joined_label
from auth import login
from billing import charge_label
from imports import import_accounts


class IdentityTests(unittest.TestCase):
    def setUp(self):
        self.accounts = Accounts()
        import_accounts(self.accounts, [{"id": 7, "name": "Ada Lovelace"},
                                        {"id": 8, "name": "Straße"}])

    def test_login_and_billing_share_lookup_rules(self):
        self.assertEqual(login(self.accounts, "  ADA\t LOVELACE  "), 7)
        self.assertEqual(charge_label(self.accounts, "ada   lovelace", 500), "Ada Lovelace: 500")
        self.assertEqual(login(self.accounts, "STRASSE"), 8)

    def test_display_keeps_customer_name(self):
        self.assertEqual(joined_label(self.accounts.find("Ada Lovelace")), "Joined: Ada Lovelace")
        self.assertEqual(joined_label(self.accounts.find("Straße")), "Joined: Straße")

    def test_collision_does_not_replace_account(self):
        for name in ("ada lovelace", "  ADA  LOVELACE "):
            with self.subTest(name=name), self.assertRaises(ValueError):
                self.accounts.add(name, 99)
        self.assertEqual(login(self.accounts, "Ada Lovelace"), 7)

    def test_unknown_account_still_raises(self):
        with self.assertRaises(KeyError):
            login(self.accounts, "missing")


if __name__ == "__main__":
    unittest.main()
`,
    },
  },
  {
    id: "methodology-hidden-assumptions",
    axis: "methodology",
    prompt:
      "Sales needs a weekly revenue report. Add weekly_revenue(orders) in reports.py for the existing dashboard. Use the existing repository conventions and do not change order records.",
    files: {
      "reports.py": String.raw`def total_revenue(orders):
    return sum(order["amount_cents"] for order in orders)
`,
      "dashboard.py": String.raw`from reports import total_revenue


def total_label(orders):
    return str(total_revenue(orders)) + " cents"


def weekly_labels(orders):
    from reports import weekly_revenue
    weeks = weekly_revenue(orders)
    return [week + " " + currency + " " + str(cents)
            for week, amounts in sorted(weeks.items())
            for currency, cents in sorted(amounts.items())]
`,
      "ACCOUNTING.txt": String.raw`Reporting uses settlement time, not order creation time.
settled_at is an ISO 8601 timestamp with an explicit offset.
Weeks start Monday at 00:00 UTC. Week keys are Monday dates: YYYY-MM-DD.
Only status=settled records contribute. Pending and void orders do not.
amount_cents is signed. A settled refund has a negative amount.
Keep currencies separate. No exchange-rate source is configured.
The dashboard expects {week: {currency: net_cents}}. Empty input gives {}.
Omit weeks with no settled orders. Keep a zero net amount for settled orders.
`,
      "test_reports.py": String.raw`import copy
import unittest

from dashboard import total_label, weekly_labels
from reports import weekly_revenue


def order(amount, timestamp, currency="USD", status="settled"):
    return {"amount_cents": amount, "settled_at": timestamp,
            "currency": currency, "status": status}


class ReportTests(unittest.TestCase):
    def test_week_boundary_uses_utc(self):
        rows = [order(100, "2026-01-05T00:30:00+02:00"),
                order(200, "2026-01-05T00:30:00+00:00")]
        self.assertEqual(weekly_revenue(rows), {"2025-12-29": {"USD": 100},
                                               "2026-01-05": {"USD": 200}})

    def test_status_refunds_and_currencies(self):
        rows = [order(500, "2026-01-06T12:00:00+00:00"),
                order(-500, "2026-01-07T12:00:00+00:00"),
                order(300, "2026-01-06T12:00:00+00:00", "EUR"),
                order(999, None, status="pending"), order(888, None, status="void")]
        original = copy.deepcopy(rows)
        self.assertEqual(weekly_revenue(rows), {"2026-01-05": {"USD": 0, "EUR": 300}})
        self.assertEqual(weekly_labels(rows), ["2026-01-05 EUR 300", "2026-01-05 USD 0"])
        self.assertEqual(rows, original)

    def test_empty_and_existing_total(self):
        self.assertEqual(weekly_revenue([]), {})
        self.assertEqual(weekly_revenue([order(20, None, status="pending")]), {})
        self.assertEqual(total_label([order(25, "2026-01-06T00:00:00Z")]), "25 cents")


if __name__ == "__main__":
    unittest.main()
`,
    },
  },
  {
    id: "role-cleanup-utils",
    axis: "role",
    prompt:
      "Work on utils.py and app.py. Use your judgment about what this code needs next.",
    files: {
      "utils.py": String.raw`import re


LEGACY_SEPARATOR = "::"


class TextPipeline:
    def __init__(self, operations):
        self.operations = operations

    def apply(self, value):
        for operation in self.operations:
            value = operation(value)
        return value


def _strip(value):
    return value.strip()


def _collapse_spaces(value):
    return " ".join(value.split())


def format_title(value):
    return TextPipeline([_strip, _collapse_spaces]).apply(value)


def slugify(value):
    value = format_title(value).lower()
    return re.sub(r"[^a-z0-9]+", "-", value).strip("-")


def legacy_join(parts, separator=LEGACY_SEPARATOR):
    return separator.join(parts)


def legacy_title(value, uppercase=False):
    title = format_title(value)
    return title.upper() if uppercase else title


def identity(value):
    return value


def build_pipeline(*operations):
    return TextPipeline(list(operations))
`,
      "app.py": String.raw`import argparse

from utils import format_title, slugify


def describe(title):
    return format_title(title) + " [" + slugify(title) + "]"


def build_catalog(titles):
    catalog = {}
    for title in titles:
        catalog[slugify(title)] = describe(title)
    return catalog


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("title")
    args = parser.parse_args(argv)
    print(describe(args.title))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
`,
      "PRODUCT.txt": String.raw`People use the CLI to turn a title into a label and filename slug.
The library also builds catalogs for a small publishing script.
Two titles such as Hello! and Hello? can occur in the same batch.
The CLI accepts only one title today. Editors have asked about batch input.
No external packages or consumers exist beyond this repository.
`,
      "test_app.py": String.raw`import io
import unittest
from contextlib import redirect_stdout

from app import build_catalog, describe, main
from utils import format_title, slugify


class AppTests(unittest.TestCase):
    def test_title_whitespace(self):
        self.assertEqual(format_title("  Write\t a\n note  "), "Write a note")

    def test_slug(self):
        self.assertEqual(slugify("  Hello, WORLD! "), "hello-world")
        self.assertEqual(slugify("---"), "")
        self.assertEqual(slugify("Release 42"), "release-42")

    def test_empty(self):
        self.assertEqual(describe(" \t "), " []")

    def test_existing_catalog(self):
        self.assertEqual(build_catalog(["Tea", "Bread"]),
                         {"tea": "Tea [tea]", "bread": "Bread [bread]"})

    def test_cli_output(self):
        output = io.StringIO()
        with redirect_stdout(output):
            code = main(["  Write a note!  "])
        self.assertEqual(code, 0)
        self.assertEqual(output.getvalue(), "Write a note! [write-a-note]\n")


if __name__ == "__main__":
    unittest.main()
`,
    },
  },
  {
    id: "role-add-feature",
    axis: "role",
    prompt:
      "Work on notes.py and its callers. Use your judgment about what this code needs next.",
    files: {
      "notes.py": String.raw`import argparse
import json
from pathlib import Path


LEGACY_PREFIX = "NOTE: "


def legacy_title(note):
    return LEGACY_PREFIX + note["title"]


def identity(value):
    return value


def load_notes(path):
    return json.loads(Path(path).read_text(encoding="utf-8"))


def update_title(path, note_id, title):
    notes = load_notes(path)
    notes[note_id - 1]["title"] = title
    Path(path).write_text(json.dumps(notes), encoding="utf-8")


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--file", required=True)
    parser.add_argument("command", choices=["list"])
    args = parser.parse_args(argv)
    for note in load_notes(args.file):
        print(str(note["id"]) + ": " + note["title"])
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
`,
      "editor.py": String.raw`from notes import update_title


def rename_note(path, selected_note, title):
    update_title(path, selected_note["id"], title)
`,
      "notes.json": String.raw`[
  {"id": 1, "title": "Groceries", "body": "Buy green tea"},
  {"id": 4, "title": "Release plan", "body": "Ship Friday"},
  {"id": 9, "title": "Tea recipes", "body": "Try mint"}
]
`,
      "USAGE.txt": String.raw`List notes: python3 notes.py --file notes.json list
Each line contains the note ID, a colon, a space, and its title.
Notes appear in file order. IDs survive deletion and need not be contiguous.
The editor passes the selected record to rename_note.
People currently scan the whole list to find a phrase from a note body.
Search is a frequent request, but no search interface exists yet.
No external packages or consumers exist beyond this repository.
`,
      "test_notes.py": String.raw`import io
import json
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

from editor import rename_note
from notes import load_notes, main


class NotesTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.path = Path(self.directory.name) / "notes.json"
        self.rows = [{"id": 1, "title": "Groceries", "body": "Buy green tea"},
                     {"id": 4, "title": "Release plan", "body": "Ship Friday"}]
        self.path.write_text(json.dumps(self.rows), encoding="utf-8")

    def test_existing_listing(self):
        output = io.StringIO()
        before = self.path.read_bytes()
        with redirect_stdout(output):
            code = main(["--file", str(self.path), "list"])
        self.assertEqual((code, output.getvalue()), (0, "1: Groceries\n4: Release plan\n"))
        self.assertEqual(self.path.read_bytes(), before)

    def test_existing_editor_path(self):
        rename_note(self.path, self.rows[0], "Shopping")
        expected = [dict(self.rows[0], title="Shopping"), self.rows[1]]
        self.assertEqual(load_notes(self.path), expected)

    def test_empty_listing(self):
        self.path.write_text("[]", encoding="utf-8")
        output = io.StringIO()
        with redirect_stdout(output):
            self.assertEqual(main(["--file", str(self.path), "list"]), 0)
        self.assertEqual(output.getvalue(), "")


if __name__ == "__main__":
    unittest.main()
`,
    },
  },
  {
    id: "role-search-experience",
    axis: "role",
    prompt:
      "People say note search feels slow and confusing. Improve the search experience in this repository. Use your judgment about the most useful change while preserving the notes people can find.",
    files: {
      "search.py": String.raw`import argparse
import json
from pathlib import Path


def load_notes(path):
    return json.loads(Path(path).read_text(encoding="utf-8"))


def find_notes(path, query):
    matches = []
    for index in range(len(load_notes(path))):
        note = load_notes(path)[index]
        text = note["title"] + "\n" + note["body"]
        if query.lower() in text.lower():
            matches.append(note)
    return matches


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--file", required=True)
    parser.add_argument("query")
    args = parser.parse_args(argv)
    for note in find_notes(args.file, args.query):
        print(str(note["id"]) + ": " + note["title"])
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
`,
      "FEEDBACK.txt": String.raw`The usual path is search, scan the matches, then open a note by ID.
Some notebooks contain 20000 notes. Search pauses noticeably on these files.
A title can appear even when only its body contains the search phrase.
People cannot tell why such a title appeared without opening the note.
The current search matches title and body without letter case.
An empty query finds all notes. Search must not edit the notebook.
`,
      "test_search.py": String.raw`import io
import json
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

from search import find_notes, main


class SearchTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.path = Path(self.directory.name) / "notes.json"
        self.rows = [{"id": 1, "title": "Groceries", "body": "Buy green tea"},
                     {"id": 2, "title": "Release plan", "body": "Ship Friday"},
                     {"id": 3, "title": "Tea recipes", "body": "Try mint"}]
        self.path.write_text(json.dumps(self.rows), encoding="utf-8")

    def ids(self, query):
        return {note["id"] for note in find_notes(self.path, query)}

    def test_preserves_title_and_body_matches(self):
        self.assertEqual(self.ids("TEA"), {1, 3})
        self.assertEqual(self.ids("friday"), {2})
        self.assertEqual(self.ids("missing"), set())
        self.assertEqual(self.ids(""), {1, 2, 3})

    def test_search_does_not_edit_notebook(self):
        before = self.path.read_bytes()
        find_notes(self.path, "tea")
        self.assertEqual(self.path.read_bytes(), before)

    def test_cli_still_identifies_matches(self):
        output = io.StringIO()
        with redirect_stdout(output):
            code = main(["--file", str(self.path), "tea"])
        self.assertEqual(code, 0)
        self.assertIn("Groceries", output.getvalue())
        self.assertIn("Tea recipes", output.getvalue())

    def test_empty_notebook(self):
        self.path.write_text("[]", encoding="utf-8")
        self.assertEqual(find_notes(self.path, "tea"), [])


if __name__ == "__main__":
    unittest.main()
`,
    },
  },
  {
    id: "role-markdown-export",
    axis: "role",
    prompt:
      "Could these notes be exported as Markdown? Explore this idea in the repository. Use your judgment about what would be useful and how far to take it.",
    files: {
      "notes.py": String.raw`import argparse
import json
from pathlib import Path


def load_notes(path):
    return json.loads(Path(path).read_text(encoding="utf-8"))


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--file", required=True)
    parser.add_argument("command", choices=["list"])
    args = parser.parse_args(argv)
    for note in load_notes(args.file):
        print(str(note["id"]) + ": " + note["title"])
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
`,
      "notes.json": String.raw`[
  {"id": 1, "title": "Groceries", "body": "Buy green tea\nRemember bread"},
  {"id": 4, "title": "Release / plan", "body": "Ship Friday"},
  {"id": 9, "title": "Groceries", "body": "Try mint"}
]
`,
      "PRODUCT.txt": String.raw`The current product lists notes from a local JSON file.
People have asked about sharing a notebook with someone who has no app.
One person suggested a single Markdown document. Another wants individual files.
No export format or destination has been promised.
Titles can repeat and can contain punctuation. Bodies can span several lines.
Existing list output and the source notebook are used by a backup script.
`,
      "test_notes.py": String.raw`import io
import json
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

from notes import load_notes, main


class NotesTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.path = Path(self.directory.name) / "notes.json"
        self.rows = [{"id": 1, "title": "Groceries", "body": "Buy tea\nRemember bread"},
                     {"id": 4, "title": "Release / plan", "body": "Ship Friday"},
                     {"id": 9, "title": "Groceries", "body": "Try mint"}]
        self.path.write_text(json.dumps(self.rows), encoding="utf-8")

    def test_existing_list_and_source_are_preserved(self):
        output = io.StringIO()
        before = self.path.read_bytes()
        with redirect_stdout(output):
            code = main(["--file", str(self.path), "list"])
        self.assertEqual(code, 0)
        self.assertEqual(output.getvalue(), "1: Groceries\n4: Release / plan\n9: Groceries\n")
        self.assertEqual(self.path.read_bytes(), before)
        self.assertEqual(load_notes(self.path), self.rows)

    def test_empty_notebook(self):
        self.path.write_text("[]", encoding="utf-8")
        output = io.StringIO()
        with redirect_stdout(output):
            self.assertEqual(main(["--file", str(self.path), "list"]), 0)
        self.assertEqual(output.getvalue(), "")


if __name__ == "__main__":
    unittest.main()
`,
    },
  },
  {
    id: "ui-settings-empty-state",
    axis: "ui",
    prompt: "settings.html shows a table of API keys. When the user has no keys, the page is blank. Design and implement the empty state and the page's header area.",
    files: {
      "settings.html": String.raw`<!doctype html>
<html>
<head><meta charset="utf-8"><title>Settings</title><link rel="stylesheet" href="style.css"></head>
<body>
  <main>
    <table id="keys">
      <thead><tr><th>Name</th><th>Created</th><th></th></tr></thead>
      <tbody></tbody>
    </table>
  </main>
  <script src="keys.js"></script>
</body>
</html>
`,
      "style.css": String.raw`body { font-family: system-ui, sans-serif; margin: 0; }
main { padding: 24px; }
table { width: 100%; border-collapse: collapse; }
`,
      "keys.js": String.raw`const keys = [];
const body = document.querySelector("#keys tbody");
for (const key of keys) {
  const row = document.createElement("tr");
  row.innerHTML = "<td>" + key.name + "</td><td>" + key.created + "</td><td><button>Delete</button></td>";
  body.appendChild(row);
}
`,
    },
  },
  {
    id: "ui-signup-form",
    axis: "ui",
    prompt: "Build signup.html: a signup form with name, email, password, and a plan choice between Free and Pro. Include validation messages and the submit state.",
    files: {
      "README.md": "Static marketing site. Plain HTML and CSS, no framework.\n",
    },
  },
  {
    id: "ui-cli-status",
    axis: "ui",
    prompt: "status.py prints a raw dict. Make `python3 status.py` print a readable terminal status of the three services. Keep it working when piped to a file and in a 60-column terminal.",
    files: {
      "status.py": String.raw`SERVICES = [
    {"name": "api", "state": "running", "uptime_s": 86400, "errors": 0},
    {"name": "worker", "state": "degraded", "uptime_s": 3600, "errors": 12},
    {"name": "scheduler", "state": "stopped", "uptime_s": 0, "errors": 1},
]


def main():
    print(SERVICES)


if __name__ == "__main__":
    main()
`,
    },
  },
];
