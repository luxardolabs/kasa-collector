# luxarch:logging asset v19 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit logging`.
"""The fleet's ONE logging setup: standard-library `logging`, one JSON line per record on stdout.

Why the standard library: every log platform documents it as the integration point, every third-party
library logs through it, and structlog runs on top of it (sources in `luxarch --playbook logging`).

Why the collision fix: `Logger.makeRecord` raises `KeyError("Attempt to overwrite %r in LogRecord")` for any
`extra=` key that is already a LogRecord attribute (`name`, `filename`, `module`, `args`, `message`, ...),
so a log call crashes, usually inside an `except` branch. The Python docs name `makeRecord` as the method to
override; `configure_logging()` installs an override that keeps the value under `extra_<key>` ON THE RECORD
instead. Installed on `logging.Logger` itself, so it covers every logger, including ones created before
`configure_logging()` ran and third-party ones.

Why `attributes`: the JSON line keeps the module's own fields (timestamp, level, service, version, module,
...) at the top level and every caller field (`extra=`, `log_context`) under `attributes`, UNDER ITS OWN
NAME, because nothing a caller passes can collide with the envelope or with LogRecord's internals. This is
OpenTelemetry's log data model and Elastic ECS's rule for custom fields.

Use, once, in the process entrypoint (`app/main.py`, a collector's `__main__`), before serving:

    from app.core.logging_config import configure_logging

    configure_logging(service="demo", version=settings.version, environment=settings.environment)

Then log as before: `logger = logging.getLogger(__name__)`, `logger.info("order paid", extra={...})`.
Per-request context (on every line logged inside it, across awaits):

    with log_context(request_id=rid, trace_id=tid):
        response = await call_next(request)

Starting uvicorn from code with an app OBJECT (`uvicorn.run(app)`, `uvicorn.Config(app)`) re-applies
uvicorn's own text config after this one: pass `log_config=None`. Under the `uvicorn app.main:app` CLI each
worker imports the app and logs through this module, but with `--workers` above 1 (or `--reload`) PID 1 is
uvicorn's supervisor, which never imports the app: its start, stop and child-died lines are uvicorn's plain
text. Start such a server from the service's own entrypoint instead (`python -m app.main`: call
`configure_logging()`, then run uvicorn), so the supervisor logs through this module too. A single process
passes the app object it already built: `uvicorn.run(app, host=..., port=..., log_config=None)`. The import
string, `uvicorn.run("app.main:app", workers=n, reload=..., log_config=None)`, is for workers above 1 or
reload: each child imports the module, and the parent, which ran it as `__main__`, holds a supervisor's
copy, so module-level work that must run once stays out of the module the parent runs. A separate process (a
`multiprocessing` spawn/forkserver child, a script) starts with stock logging: call `configure_logging()`
there too.

One writer. A library that puts a stream handler on its own logger (at import or later, with `propagate` on
or off) would write bare text the redactor never sees, so while this module's handler is on the root logger
no other stream handler that writes to a file or a file descriptor is called: the record goes to this
module's handler. The library's loggers are left as they are, their levels included. A handler that collects
in memory (a test's capture) or is not a `logging.StreamHandler` still receives its records, a logger with
no handler and `propagate` off stays off (a warning or worse from one is written here, where stock logging
would print it bare on stderr), and a root logger something else has since reconfigured behaves as stock
logging does.

A service that logs personal data (transcripts, prompts, emails, tokens) passes a redactor, and every line
goes through it before it is written: `configure_logging(..., redact=scrub)`, where `scrub` takes the line
as a dict and returns the dict to write. It sees the message, the bound context, every `extra=` field and
the traceback, in JSON and text mode alike. A field that is not written as it is (a list, a dict, bytes, an
error: anything but a string, a number, a bool or None) is shown to it a second time as the text the line
writes for it (JSON mode: the field's JSON, `str()` for what JSON cannot hold; text mode: `str()`), so a
secret inside a non-string field is scrubbed in the form it is written, not guessed at from the object. A
field it leaves alone the second time is written as before; one it changes is written as the text it
returned. The line's own part (message and traceback) carries the record's `logger`, so one redactor can
scrub those by logger as well as by value; the caller's fields are a call of their own, without it. If it
raises, the line is written with its fixed fields only and a `redaction_error`: never the unscrubbed
content, never lost. A record that cannot be written at all (a message with no place for its arguments) is
reported on stderr by logger, file, line and error type only, with a redactor or without, and a stderr that
is gone too (a closed pipe) never turns the log call into an exception. The traceback is always rendered
from the exception itself, never taken from `record.exc_text`, which any other handler's formatter may have
filled first.

Trace ids on every line logged inside a span: pass the tracing module's source, `configure_logging(...,
trace_ids=current_trace_ids)` (`luxarch --emit telemetry`), and each record made while a span is current
carries `trace_id` and `span_id`; outside a span, neither. The source is called when the record is made, in
the caller's context, so a line formatted later still names its own span. A source that raises costs the
line its ids, never the line.

No character in a record stops it being written, and every line is text UTF-8 can carry. A lone surrogate
(which a client reaches by naming a form charset such as `unicode_escape`) is written as the six characters
of its escape, `\\ud800`, so a JSON line parses to that text, never to a character, and two of them cannot
be read back as the emoji their pair would spell. A JSON record is one line by any reader's count: U+0085,
U+2028 and U+2029 are written as JSON escapes. In text mode every control character but a tab in the message
or a field is written as its escape (`\\n`, `\\x1b`, `\\u2028`), so a field can neither add a line nor drive
the terminal; a traceback follows on lines of its own, each indented and escaped the same way, so not even
an exception message can start a line that reads as a record. The escape is text: a client who types those
six characters is logged the same way.

`LOG_LEVEL` sets the root level (default INFO). Per-logger levels: pass `configure_logging(...,
levels={"sqlalchemy.engine": "WARNING"})` for the code's defaults, and set
`LOG_MODULE_LEVELS='{"app.services.ingest": "DEBUG"}'` to override one at runtime. `LOG_FORMAT=text` gives a
plain human-readable line for local development; anything that ships emits JSON.

A pydantic, FastAPI or jsonschema validation error's text quotes the value that failed, a submitted password
included, and a pydantic serializer error quotes the value it could not serialize, so no line carries
either: a traceback whose exception chain (cause, context, exception group, or an exception's own arguments)
holds one keeps its frames under a message naming the exception type, and one in a `%` argument, an `extra=`
field or a `log_context` field, at any depth of a list, tuple, set or dict, is written as its type. An entry
of its `errors()`, from pydantic 2 or its v1 API, whole or with parts left out (`include_input=False`), is
known as a dict with a `loc`, or a `type` pydantic uses, beside a `msg`, an `input` or a `ctx`, and so is an
object or a named tuple with those fields. Wherever it is passed its `input` is written as `[withheld]`, and
its `msg` and `ctx` too unless its type is one of pydantic's own whose message is a fixed text: a
validator's own message (`value_error`, `assertion_error`, a custom error type, every type of the v1 API)
may quote the value. Its other keys are written as passed, `loc` among them, which can hold a key the client
chose (an extra field's name, a dict's key). An exception whose arguments or attributes
(`HTTPException(detail=err.errors())`) hold either is withheld as one, and an object whose instance dict or
slots hold one (a dataclass of results) is written as its type. Text the application builds itself
(`f"failed: {err}"`, `str(err)`, `err.json()`) is already a string when the log call is made. Where the
record carries the error itself (`logger.exception`, asyncio's "never retrieved" line), that error's text is
replaced in the message and in each text field; anywhere, the `input_value=` of pydantic's own wording is
cut, with the message in front of it when that may quote it. Any other such text, and a part taken out of an
entry (`entry["msg"]`), is written as it is: log `err.errors()` instead. Never log a request's body
(`RequestValidationError.body`): it is the whole submitted value. A custom error type named like one of
pydantic's own keeps its message; an object whose text comes from state outside its instance dict and slots
is written as it renders.

An HTTP client's error whose message quotes the server's response (the generated OpenAPI clients' `HTTP
response headers:` and `HTTP response body:`, InfluxDB's and Kubernetes' among them) carries `Set-Cookie`,
whatever else a proxy adds, and a body that can quote what was sent. It is withheld as a validation error
is, keeping its type and HTTP status. Text that already holds that block (`str(err)`, a message a library
built) is written up to it, and the rest is replaced, in every part of the line.

The value of a header named `set-cookie`, `cookie`, `authorization`, `proxy-authorization` or `x-api-key`
(any case, `str` or `bytes`) is written as `[withheld]`, its name kept, wherever a log call carries it by
name: a key of a mapping (a headers object, a `dict`, the `extra=` and `log_context` fields themselves) or
the first of a two-item pair in a list, tuple or set (raw ASGI and wire headers), as the message or a `%`
argument or a field, nested in any of those. Not covered: a plain string that holds such text, a lone pair,
a header name and value passed as separate arguments, and what an object or an error holds inside it (log
`response.headers`, not the response).

A database driver's error quotes the values the caller sent in the same way (PostgreSQL's `DETAIL:  Key
(slug)=(<value>) already exists.`, asyncpg's `invalid input for query argument $1: '<value>'`, MySQL's
`Duplicate entry '<value>'`), and SQLAlchemy's wrapper repeats it beside the statement, so it is withheld as
a validation error is: an error of a class from `asyncpg`, `psycopg`, `psycopg2`, `pymysql`, `MySQLdb`,
`aiomysql` or `asyncmy`, any error `sqlalchemy.exc` defines (`PendingRollbackError` repeats the failed
flush's), named by package so this module imports none of them, and any error whose message carries
SQLAlchemy's `[parameters: ...]` or a PostgreSQL `DETAIL:` line, whatever class re-raised it. A traceback
whose chain holds one keeps its frames under a message naming the exception type and, when the driver gives
them, the error's SQLSTATE and constraint name, which identify the fault without quoting input.

Each argument and field of a log call is first searched, 20,000 values for the whole call: one that holds
none of these is written as passed, so an ordinary error with a live, cyclic object graph (an HTTP client's
status error) keeps its text. One that holds one, or that the search could not clear, is walked: what is
nested past 16 levels, or past 10,000 containers and objects, is written as its type.

Emitted, not shared: `luxarch --emit logging`. Drop it in at app/core/logging_config.py. Nothing imports
luxarch at runtime. Do not hand-edit: re-emit to update; repo.emitted_assets_current reds a stale copy and
repo.logging_canonical reds a second setup.
"""

from __future__ import annotations

import contextvars
import copy
import json
import logging
import os
import re
import sys
from collections import deque
from collections.abc import (
    Callable,
    ItemsView,
    Iterable,
    Iterator,
    KeysView,
    Mapping,
    ValuesView,
)
from contextlib import contextmanager
from datetime import UTC, date, datetime, time, timedelta
from decimal import Decimal
from functools import partial
from types import (
    BuiltinFunctionType,
    BuiltinMethodType,
    FunctionType,
    MethodType,
    ModuleType,
    TracebackType,
)
from typing import Any, TextIO, cast
from uuid import UUID

# Every attribute a bare LogRecord carries on this interpreter (taskName on 3.12+, ...), plus the two
# makeRecord also refuses. Computed, not listed, so a new CPython attribute is covered automatically.
_RECORD_ATTRS = frozenset(vars(logging.LogRecord("", 0, "", 0, "", (), None))) | {
    "message",
    "asctime",
}
# Where `_make_record` notes each caller field's own name and the record attribute it was written to
# (renamed or not). The formatter reads the VALUE from the record, so a `logging.Filter` that scrubs or
# deletes `record.email` is honoured, and writes it under the caller's name.
_FIELD_KEYS = "_log_field_keys"
# OpenTelemetry's logging instrumentation sets these record attributes; the line carries them under
# the names log platforms index (`trace_id`/`span_id`), at the top level. A `trace_id` / `span_id` the
# caller bound itself (`log_context(trace_id=...)`) is lifted there too when the instrumentation did not
# set one.
_TRACE_FIELDS = {"otelTraceID": "trace_id", "otelSpanID": "span_id"}
# A caller who passes either of these as `extra=` names its own trace: the span's pair is then not
# written, so a line never carries one id from the caller and the other from the span.
_OWN_IDS = frozenset(_TRACE_FIELDS)
# uvicorn adds an ANSI-coloured copy of every message for its own terminal handler; it is noise in JSON.
_DROPPED = frozenset({"color_message"})

# The stdlib method `configure_logging()` replaces on `logging.Logger` (named, not a literal, so the
# one line that installs it reads as what it is).
_OVERRIDDEN = "makeRecord"
_DISPATCH = "callHandlers"

# No default: a ContextVar default is shared by every context, so it must not be a mutable dict
# (ruff B039). `_bound()` reads it with an empty mapping instead.
_context: contextvars.ContextVar[Mapping[str, Any]] = contextvars.ContextVar(
    "log_context"
)


def _bound() -> Mapping[str, Any]:
    return _context.get({})


_SysExcInfo = (
    tuple[type[BaseException], BaseException, TracebackType | None]
    | tuple[None, None, None]
)


# A repo's redactor: a flat mapping in, the mapping to write out. It is called on the envelope and on
# `attributes`, so it sees every caller field under its own name, never nested; and again on each
# part's fields that are not written as they are, as the text the line writes for them.
# See `configure_logging(redact=)`.
Redactor = Callable[[dict[str, Any]], Mapping[str, Any]]
# The current span's (trace id, span id) as hex, or None outside a span. See `configure_logging(trace_ids=)`.
TraceIds = Callable[[], tuple[str, str] | None]
_trace_ids: list[TraceIds | None] = [None]
# What survives a redactor that raised: only fields the module itself wrote and no caller controls.
_SAFE_ON_FAILURE = ("timestamp", "level", "logger", "service", "version", "environment")


def _scrubbed(part: dict[str, Any], redact: Redactor) -> dict[str, Any] | str:
    """`part` through the redactor, or why it failed."""
    # Any exception, not a list: one that escaped would reach logging.Handler.handleError, which prints
    # the record's raw arguments to stderr, i.e. exactly the data the redactor exists to remove.
    try:
        # Typed as returning a Mapping; a repo's redactor may still return anything at run time.
        out = cast(object, redact(dict(part)))
    except Exception as exc:
        return type(exc).__qualname__
    if isinstance(out, Mapping):
        return dict(out)
    return f"returned {type(out).__name__}, not a mapping"


# How a line writes one value it does not write as it is: (written as that value's own structure,
# the text written). JSON mode writes a JSON-able value as its JSON; text mode, and JSON for a value
# JSON cannot hold, write a string.
_Render = Callable[[object], tuple[bool, str]]


def _as_is(value: object) -> bool:
    """A value the line writes as it is: the redactor already saw exactly what is written."""
    kind = type(value)
    if kind is float:
        return value == value and value not in (float("inf"), float("-inf"))
    return value is None or kind in (str, int, bool)


def _json_text(value: object) -> tuple[bool, str]:
    """What the JSON line writes for `value`: its JSON (`str()` for what JSON has no form for), or,
    when JSON cannot hold it at all (NaN, a non-string key, a cycle), the string `_plain` gives. One
    written as a string (an error, a path) is that string, not its JSON: there a quote or a line break
    is an escape, and a redactor's pattern that looks for one finds none."""
    try:
        text = json.dumps(value, default=str, ensure_ascii=False, allow_nan=False)
        return (False, json.loads(text)) if text.startswith('"') else (True, text)
    except Exception:  # any error a value raises costs the value, never the line
        return False, str(_plain(value))


def _str_text(value: object) -> tuple[bool, str]:
    """What the text line writes for `value`: its `str()`."""
    try:
        return False, str(value)
    except Exception:  # any error a value raises costs the value, never the line
        # a broken __str__ must not lose the log line; object's own repr cannot raise
        return False, object.__repr__(value)


def _looked_again(
    part: dict[str, Any], redact: Redactor, render: _Render
) -> dict[str, Any]:
    """`part` (the redactor's output), with each field that is not written as it is shown to the
    redactor again as the text the line writes for it: a token inside a list, bytes or an error's
    `str()` is only visible there. A field it leaves alone keeps its value (a list stays a list); one
    it changes, drops or adds is written as it returned it. If that call fails (a redactor that
    reads a field's structure is handed its text), each field is shown on its own, and a field the
    redactor fails on is withheld, naming the error: the line and its other fields are kept."""
    shown = {k: render(v) for k, v in part.items() if not _as_is(v)}
    if not shown:
        return part
    looked = _scrubbed({k: text for k, (_kept, text) in shown.items()}, redact)
    if isinstance(looked, str):
        looked = {}
        for k, (_kept, text) in shown.items():
            one = _scrubbed({k: text}, redact)
            looked.update(
                one
                if isinstance(one, dict)
                else {
                    k: f"[withheld: the redactor failed on this field as written: {one}]"
                }
            )
    out: dict[str, Any] = {}
    for k, v in part.items():
        if k not in shown:
            out[k] = v
        elif k in looked:
            kept, text = shown[k]
            out[k] = v if kept and looked[k] == text else looked[k]
    for k, v in looked.items():
        if k not in shown:
            out[k] = v
    return out


def _redacted(
    line: dict[str, Any],
    attributes: dict[str, Any],
    redact: Redactor | None,
    render: _Render,
) -> tuple[dict[str, Any], dict[str, Any]]:
    """The envelope and the attributes through the repo's redactor, each on its own, then each one's
    fields that are not written as they are once more, as written (`_looked_again`). Fails CLOSED: if
    any call raises (or returns something that is not a mapping), neither unscrubbed part is
    written; the record still is, with its fixed fields and the reason."""
    if redact is None:
        return line, attributes
    head = _scrubbed(line, redact)
    attrs = _scrubbed(attributes, redact) if attributes else {}
    if isinstance(head, dict):
        head = _looked_again(head, redact, render)
    if isinstance(attrs, dict) and attrs:
        attrs = _looked_again(attrs, redact, render)
    if isinstance(head, dict) and isinstance(attrs, dict):
        return head, attrs
    safe = {k: line[k] for k in _SAFE_ON_FAILURE if k in line}
    safe["message"] = "[REDACTED: the redactor failed on this line]"
    safe["redaction_error"] = head if isinstance(head, str) else str(attrs)
    return safe, {}


def _free_key(key: str, taken: Mapping[str, Any]) -> str:
    while key in taken or key in _RECORD_ATTRS:
        key = f"extra_{key}"
    return key


def _make_record(
    self: logging.Logger,
    name: str,
    level: int,
    fn: str,
    lno: int,
    msg: object,
    args: Any,
    exc_info: _SysExcInfo | None,
    func: str | None = None,
    extra: Mapping[str, object] | None = None,
    sinfo: str | None = None,
) -> logging.LogRecord:
    """`logging.Logger.makeRecord`, except a colliding `extra` key is renamed on the record, never
    raised on. The caller's fields are also kept under their own names for the formatter."""
    record = logging.getLogRecordFactory()(
        name, level, fn, lno, msg, args, exc_info, func, sinfo
    )
    names: dict[str, str] = {}
    record.__dict__[_FIELD_KEYS] = names
    source = _trace_ids[0]
    if source is not None and _OWN_IDS.isdisjoint(extra or ()):
        # Any exception, not a list: a tracing defect must never cost the application its log line.
        try:
            ids = cast(object, source())
        except Exception:
            ids = None
        if (
            isinstance(ids, tuple)
            and len(ids) == 2
            and all(isinstance(i, str) for i in ids)
        ):
            record.__dict__["otelTraceID"], record.__dict__["otelSpanID"] = ids
    for key, value in (extra or {}).items():
        free = _free_key(key, record.__dict__)
        record.__dict__[free] = value
        names[key] = free
    return record


# A validation error's text quotes the value that failed (`input_value=...`), a password included.
# A serializer error quotes the value it could not serialize the same way.
_QUOTING_CLASSES = frozenset(
    {
        "ValidationError",
        "ValidationException",
        "PydanticSerializationError",
        "PydanticSerializationUnexpectedValue",
    }
)
_QUOTING_PACKAGES = frozenset({"pydantic", "pydantic_core", "fastapi", "jsonschema"})
# A database driver's error quotes the values the caller sent (`Key (slug)=(<value>)`), and SQLAlchemy's
# errors repeat it (a `StatementError`, and a `PendingRollbackError` naming the flush that failed):
# each is known by its package, imported by none, and any error by the text those quotes carry. Every
# `DETAIL:` line the PostgreSQL server sends may quote a row's values (`Failing row contains (...)`,
# `Key (slug)=(...)`), so any message carrying one is withheld.
_DRIVER_PACKAGES = frozenset(
    {"asyncpg", "psycopg", "psycopg2", "pymysql", "MySQLdb", "aiomysql", "asyncmy"}
)
_WRAPPER_MODULE = "sqlalchemy.exc"
# The blocks of an HTTP client error's message that quote the server's response: its headers
# (`Set-Cookie` among them) and its body.
_RESPONSE_MARKS = ("HTTP response headers:", "HTTP response body:")
_QUOTING_TEXT = ("[parameters:", "DETAIL:")
_RESPONSE_WITHHELD = "[server response withheld]"
# The same in a JSON line: from a mark to the end of the JSON string that holds it.
_RESPONSE_JSON = re.compile(r'HTTP response (?:headers|body):(?:[^"\\]++|\\.)*+')
# What a withheld driver error keeps: its SQLSTATE and constraint name, read only in these shapes.
_SQLSTATE = re.compile(r"[0-9A-Z]{5}")
_CONSTRAINT = re.compile(r"[A-Za-z_][A-Za-z0-9_$.]{0,127}")
# The parts of an entry of a validation error's `errors()` that can quote the value that failed: its
# `input` is that value, and a validator's own `msg` and `ctx` say what the validator wrote.
_ENTRY_QUOTES = ("msg", "input", "ctx")
# What is written for a value whose name is kept.
_WITHHELD = "[withheld]"
# The pydantic error types whose `msg` is a fixed template, or one filled only from the schema
# (a bound, a pattern, the expected values, a class name): only the `input` of an entry of one of these
# is withheld. Any other entry (`value_error` and `assertion_error`, whose `msg` and `ctx` carry the
# validator's own text, every custom type, every type of the v1 API) loses all of `_ENTRY_QUOTES`.
_TEMPLATED_ERRORS = re.compile(
    r"json_type|recursion_loop|recursion_depth_exceeded|missing|frozen_field|"
    r"frozen_instance|extra_forbidden|invalid_key|model_attributes_type|"
    r"default_factory_not_called|none_required|finite_number|iterable_type|string_type|"
    r"string_unicode|string_not_ascii|dict_type|frozen_dict_type|ordered_dict_type|"
    r"counter_type|list_type|deque_type|tuple_type|set_type|set_item_not_hashable|"
    r"bool_type|bool_parsing|int_type|int_parsing|int_parsing_size|int_from_float|"
    r"float_type|float_parsing|bytes_type|missing_sentinel_error|ellipsis_error|"
    r"date_type|date_from_datetime_inexact|date_past|date_future|time_type|"
    r"datetime_type|datetime_past|datetime_future|timezone_naive|timezone_aware|"
    r"time_delta_type|frozen_set_type|callable_type|arguments_type|missing_argument|"
    r"unexpected_keyword_argument|missing_keyword_only_argument|"
    r"unexpected_positional_argument|missing_positional_only_argument|"
    r"multiple_argument_values|url_type|uuid_type|decimal_type|decimal_parsing|"
    r"fraction_type|fraction_parsing|complex_type|complex_str_parsing|greater_than|"
    r"greater_than_equal|less_than|less_than_equal|multiple_of|string_too_short|"
    r"string_too_long|bytes_too_short|bytes_too_long|url_too_long|uuid_version|"
    r"decimal_max_digits|decimal_max_places|decimal_whole_digits|literal_error|enum|"
    r"string_pattern_mismatch|model_type|dataclass_type|is_instance_of|too_short|"
    r"too_long"
)
# pydantic's other types, whose message quotes the input or an error about it.
_QUOTING_ERRORS = re.compile(
    r"value_error|assertion_error|(?:json|union_tag|datetime_object)_invalid|iteration_error|"
    r"(?:date|time|datetime|time_delta|url|uuid|date_from_datetime|datetime_from_date)_parsing|"
    r"url_syntax_violation|bytes_invalid_encoding|get_attribute_error|mapping_type"
)
# How pydantic words one error, its input's repr on the same line; and a stretch of a JSON string
# between two line breaks.
_WORDED = ("input_value=", ", input_type=")
_WORDED_TYPE = re.compile(r"\[type=(\w+), $")
_JSON_STRETCH = re.compile(r'(?:[^"\\]|\\[^n])++')
# The containers looked into, and how deep: one nested deeper is written as its type, never printed.
_CONTAINERS = (list, tuple, set, frozenset, deque)
_MAX_DEPTH = 16
# The types a container made only of is written as it is, unwalked: none of them can hold a validation
# error. Exact types: a subclass (a `str` subclass with its own `__str__`) is walked.
_SCALARS = frozenset((str, bytes, int, float, bool, type(None), datetime)) | frozenset(
    (date, time, timedelta, UUID, Decimal)
)


# Values written as they are (subclasses included): they hold nothing a walk could reach.
_SCALAR_BASES = (
    str | bytes | int | float | complex | date | time | timedelta | UUID | Decimal
)


def _all_scalar(values: Iterable[object]) -> bool:
    return set(map(type, values)) <= _SCALARS


# Objects whose attributes are not a value's data: walked, they would reach a whole module or class.
_OPAQUE = (
    type
    | ModuleType
    | FunctionType
    | BuiltinFunctionType
    | MethodType
    | BuiltinMethodType
)
# The classes asyncio's tasks and futures are built on (C's and Python's).
_FUTURES = frozenset({"_asyncio", "asyncio.futures"})
# How many containers and objects one look walks: past it, each is written as its type.
_MAX_NODES = 10_000


_CLEAR = sys.maxsize  # no answer below a value leaned on an ancestor's


class _Walk:
    """One look through the values of one log call: which of its arguments or fields hold a
    validation error at all (one search each, before any walk), the objects on the current path and
    where (a cycle), the ones answered, and how many more it may walk."""

    def __init__(self, *roots: object) -> None:
        self.holds = _found_in(roots)
        self.at: dict[int, int] = {}  # id -> its place on the current path
        # the highest ancestor a cycle below the current value reached
        self.low = _CLEAR
        self.done: dict[int, object] = {}
        # copies the walk made, alive so their ids are never reused
        self.kept: list[object] = []
        self.left = _MAX_NODES


def _is_error_entry(value: Mapping[Any, Any]) -> bool:
    """One entry of a validation error's `errors()`, whichever of its parts it was made with:
    pydantic 2 leaves `input` and `ctx` out when it is asked to, the v1 API has no `input`, and an
    application keeps the ones it wants. One without its `loc` is known by its `type`."""
    if not any(part in value for part in _ENTRY_QUOTES):
        return False
    kind = value.get("type")
    return "loc" in value or (
        isinstance(kind, str)
        and (
            {"msg", "input"} <= set(value)
            or _is_templated(value)
            or _QUOTING_ERRORS.fullmatch(kind) is not None
        )
    )


def _is_templated(entry: Mapping[Any, Any]) -> bool:
    kind = entry.get("type")
    return isinstance(kind, str) and _TEMPLATED_ERRORS.fullmatch(kind) is not None


def _told(entry: Mapping[Any, Any]) -> dict[Any, Any]:
    """The entry with each part that can quote the value written as withheld: a `type` that is an
    error object too, which pydantic takes for one, since its text is the message."""
    quotes = ("input",) if _is_templated(entry) else _ENTRY_QUOTES
    return {
        k: _WITHHELD if k in quotes or (k == "type" and not isinstance(v, str)) else v
        for k, v in entry.items()
    }


def _is_error_wrapper(value: object) -> bool:
    """What pydantic's v1 API holds an error in before `errors()` words it (`err.raw_errors`): its
    repr is the validator's own message."""
    return any(
        cls.__name__ == "ErrorWrapper"
        and cls.__module__.partition(".")[0] in _QUOTING_PACKAGES
        for cls in type(value).__mro__
    )


def _viewed(value: object) -> object:
    """The mapping behind its `keys()`, `values()` or `items()`, or `value` itself."""
    if isinstance(value, KeysView | ValuesView | ItemsView):
        return getattr(value, "mapping", getattr(value, "_mapping", value))
    return value


def _entry_in(value: object) -> Mapping[Any, Any] | None:
    """The `errors()` entry `value` is: a mapping, a view of one, a named tuple or an object."""
    viewed = _viewed(value)
    if isinstance(viewed, Mapping):
        named = viewed
    elif isinstance(value, tuple):
        named = dict(zip(getattr(value, "_fields", ()), value, strict=False))
    elif isinstance(value, (BaseException, *_CONTAINERS)):
        return None  # none of them is an entry itself; what each holds is looked into
    elif isinstance(value, _SCALAR_BASES | _OPAQUE):
        return None
    else:
        named = _named(value)
    return named if _is_error_entry(named) else None


def _attributes(value: object) -> list[object]:
    return list(_named(value).values())


def _named(value: object) -> dict[str, object]:
    """What an object's `repr` / `str` is usually built from: its instance dict and its slots (a
    dataclass's fields are one or the other), read without running the class's own `__getattr__`;
    a `partial`'s arguments; an asyncio task's outcome, which reading here does not mark as retrieved."""
    if isinstance(value, partial):
        return {"args": value.args, "keywords": value.keywords}
    found: dict[str, object] = {}
    try:
        own = object.__getattribute__(value, "__dict__")
    except AttributeError:
        own = None
    if isinstance(own, dict):
        found.update(own)
    for cls in type(value).__mro__:
        if cls.__name__ == "Future" and cls.__module__ in _FUTURES:
            found |= {k: getattr(value, k, None) for k in ("_exception", "_result")}
        slots = cls.__dict__.get("__slots__", ())
        for name in (slots,) if isinstance(slots, str) else slots:
            if not isinstance(name, str) or name in ("__dict__", "__weakref__"):
                continue
            if name.startswith("__") and not name.endswith("__"):
                name = f"_{cls.__name__.lstrip('_')}{name}"
            try:
                found[name] = object.__getattribute__(value, name)
            except AttributeError:
                continue
    return found


def _holds_input(values: list[object], walk: _Walk, depth: int) -> bool:
    return not _all_scalar(values) and any(
        _withheld(v, walk, depth) is not v for v in values
    )


def _quotes_input(exc: BaseException, walk: _Walk, depth: int) -> bool:
    """Whether `exc` is a pydantic or FastAPI validation error or a database driver error (classes
    named by package, so this module imports none), or anything in its cause / context chain, its
    exception group or its arguments is one or holds one, or an entry of one's `errors()`."""
    if _quotes_by_class(exc):
        return True
    members = getattr(exc, "exceptions", None)
    inner = (
        [m for m in members if isinstance(m, BaseException)]
        if isinstance(members, tuple)
        else []
    )
    for linked in [exc.__cause__, exc.__context__, *inner]:
        if linked is not None and _withheld(linked, walk, depth) is not linked:
            return True
    args = exc.args
    if not isinstance(args, tuple) or _withheld(args, walk, depth + 1) is not args:
        return True
    # what `str()` of an exception often reads instead of its args (`HTTPException.detail`)
    return _holds_input(_attributes(exc), walk, depth + 1)


def _is_validation_error(exc: BaseException) -> bool:
    """A pydantic or FastAPI validation error, by its class alone (named by package, so this module
    imports neither)."""
    return any(
        cls.__module__.partition(".")[0] in _QUOTING_PACKAGES
        and cls.__name__ in _QUOTING_CLASSES
        for cls in type(exc).__mro__
    )


def _is_driver_error(exc: BaseException) -> bool:
    """A database driver's error, or any error SQLAlchemy defines, by its class alone."""
    return any(
        cls.__module__.partition(".")[0] in _DRIVER_PACKAGES
        or cls.__module__ == _WRAPPER_MODULE
        for cls in type(exc).__mro__
    )


def _quotes_by_text(exc: BaseException) -> bool:
    """An error whose message carries a statement's parameters or a PostgreSQL DETAIL line,
    whatever its class (an application's own error built from one); a message that cannot be read
    counts as one."""
    try:
        text = str(exc)
    except Exception:
        return True
    if any(mark in text for mark in _RESPONSE_MARKS):
        return True
    return any(mark in text for mark in _QUOTING_TEXT)


def _quotes_by_class(exc: BaseException) -> bool:
    """An error whose text quotes input by what it is: a validation error or a driver error, or one
    whose message carries a driver's quote."""
    return _is_validation_error(exc) or _is_driver_error(exc) or _quotes_by_text(exc)


def _fact(value: object, names: tuple[str, ...], shape: re.Pattern[str]) -> str | None:
    """The first of `names` on `value` (a dotted name reads through an attribute) that is a string of
    `shape`, else None, never raising."""
    for name in names:
        found: object = value
        try:
            for part in name.split("."):
                found = getattr(found, part, None)
        except Exception:
            continue
        if type(found) is str and shape.fullmatch(found):
            return found
    return None


def _response_status(exc: BaseException) -> str:
    """` (HTTP 503)` for an error whose message quotes a server's response and names its status, else
    "", never raising."""
    try:
        text, status = str(exc), getattr(exc, "status", None)
    except Exception:
        return ""
    if type(status) is int and any(mark in text for mark in _RESPONSE_MARKS):
        return f" (HTTP {status})"
    return ""


def _chain(exc: BaseException) -> Iterator[BaseException]:
    """`exc` and each error in its cause / context chain and its groups, the nearest first."""
    todo: list[object] = [exc]
    seen: dict[int, object] = {}
    while todo and len(seen) < 64:
        item = todo.pop(0)
        if not isinstance(item, BaseException) or id(item) in seen:
            continue
        seen[id(item)] = item
        yield item
        members = getattr(item, "exceptions", None)
        todo += [item.__cause__, item.__context__]
        todo += members if isinstance(members, tuple) else ()


def _driver_facts(exc: BaseException) -> str:
    """` (SQLSTATE 23505, constraint uq_page_slug)` for the first driver error in `exc`'s chain that
    gives either, or ` (HTTP 503)` for a response error, else "": the facts that name the fault
    without quoting what was sent."""
    for item in _chain(exc):
        answered = _response_status(item)
        if answered:
            return answered
        if _is_driver_error(item):
            state = _fact(item, ("sqlstate", "pgcode"), _SQLSTATE)
            name = _fact(item, ("constraint_name", "diag.constraint_name"), _CONSTRAINT)
            said = [f"SQLSTATE {state}"] if state else []
            said += [f"constraint {name}"] if name else []
            if said:
                return f" ({', '.join(said)})"
    return ""


# How many values the one search of a log call looks at before it stops, finding nothing.
_MAX_SEARCHED = 20_000


def _below(value: object) -> list[object]:
    """The values the search looks into next: what the walk would reach from `value`."""
    if isinstance(value, BaseException):
        members = getattr(value, "exceptions", None)
        return [
            value.__cause__,
            value.__context__,
            *(members if isinstance(members, tuple) else ()),
            *(value.args if isinstance(value.args, tuple) else (value.args,)),
            *_attributes(value),
        ]
    if isinstance(value, Mapping):
        return [*value.keys(), *value.values()]
    if isinstance(value, (*_CONTAINERS, KeysView, ValuesView, ItemsView)):
        return list(value)
    if isinstance(value, _SCALAR_BASES | _OPAQUE):
        return []
    return _attributes(value)


def _found_in(roots: tuple[object, ...]) -> list[bool]:
    """For each argument or field of one log call, whether it is or holds a validation error or an
    `errors()` entry: an iterative search of each, in order. Only an argument that holds one is walked
    and withheld, so an ordinary error whose live response graph is cyclic or large is written as passed.
    The searches of one call share `_MAX_SEARCHED` values: an argument not cleared within it, or holding
    a value the search cannot read, is walked, as one that holds input is."""
    holds: list[bool] = []
    searched = 0
    for root in roots:
        if searched >= _MAX_SEARCHED:
            holds.append(True)  # not cleared: the bounded walk decides
            continue
        found, used = _search(root, _MAX_SEARCHED - searched)
        searched += used
        holds.append(found)
    return holds


def _search(root: object, budget: int) -> tuple[bool, int]:
    """Whether `root` is or holds a validation error or an `errors()` entry, and how many values the
    search looked at. Not cleared within `budget` values counts as found."""
    seen: dict[int, object] = {}  # each value held, so no id is reused meanwhile
    todo = [root]
    while todo:
        if len(seen) >= budget:
            return True, len(seen)
        item = todo.pop()
        if (
            item is None
            or isinstance(item, str | bytes | int | float)
            or id(item) in seen
        ):
            continue
        seen[id(item)] = item
        try:
            if isinstance(item, BaseException) and _quotes_by_class(item):
                return True, len(seen)
            if _entry_in(item) is not None or _is_error_wrapper(item):
                return True, len(seen)
            below = _below(item)
            if not _all_scalar(below):  # rows of plain values hold nothing to find
                todo.extend(reversed(below))
        except Exception:  # any error, not only the value errors
            return True, len(seen)  # a value it cannot read is not one it has cleared
    return False, len(seen)


def _withheld(value: object, walk: _Walk, depth: int) -> object:
    """`value` itself when it holds no validation error, else a copy without one: such an error is
    written as its type, an `errors()` entry without its `input`."""
    if value is None or isinstance(value, str | bytes | int | float):
        return value
    key = id(value)
    if key in walk.done:
        return walk.done[key]
    if key in walk.at:
        # a cycle: the value is being answered further up. What is answered below it until then
        # leans on that answer, so it is not kept (`walk.low`).
        walk.low = min(walk.low, walk.at[key])
        return value if isinstance(value, BaseException) else "[...]"
    if walk.left <= 0:
        return f"<{type(value).__qualname__}: too much to look through, withheld>"
    walk.left -= 1
    place = len(walk.at)
    walk.at[key] = place
    outer = walk.low
    walk.low = _CLEAR
    try:
        out = _withheld_new(value, walk, depth)
    # whatever a value raises while walked, it is withheld, never the line
    except Exception:
        out = f"<{type(value).__qualname__}: unreadable, withheld>"
    finally:
        del walk.at[key]
        inner = walk.low
        # kept only when no cycle below it reached past it: then the answer is its own
        if inner >= place:
            walk.done[key] = out
            inner = _CLEAR
        walk.low = min(outer, inner)
    return out


def _root(value: object, walk: _Walk, place: int, depth: int) -> object:
    """An argument or field of the log call: walked only when its search found a validation error."""
    return _withheld(value, walk, depth) if walk.holds[place] else value


def _entry_withheld(
    value: object, entry: Mapping[Any, Any], walk: _Walk, depth: int
) -> object:
    """`value`, an `errors()` entry in one form or another, without what can quote what failed."""
    left = {
        _withheld(k, walk, depth + 1): _withheld(v, walk, depth + 1)
        for k, v in _told(entry).items()
    }
    if isinstance(value, KeysView) or all(
        left.get(k, _WITHHELD) is v for k, v in entry.items()
    ):
        return value
    if isinstance(value, ValuesView | ItemsView):
        return list(left.items() if isinstance(value, ItemsView) else left.values())
    if isinstance(value, Mapping):
        return left
    shown = {k: v for k, v in left.items() if not str(k).startswith("_")}
    return f"<{type(value).__qualname__} {shown}>"


def _withheld_new(value: object, walk: _Walk, depth: int) -> object:
    entry = _entry_in(value) if depth < _MAX_DEPTH else None
    if entry is not None:
        return _entry_withheld(value, entry, walk, depth)
    if isinstance(value, KeysView | ValuesView | ItemsView):
        # `.keys()`, `.values()`, `.items()` render what they view
        items = list(value)
        walk.kept.append(items)
        hidden = _withheld(items, walk, depth)
        return value if hidden is items else hidden
    if isinstance(value, BaseException):
        if _quotes_input(value, walk, depth):
            status = _response_status(value)
            return f"<{type(value).__qualname__}{status}: input withheld>"
        return value
    container = isinstance(value, Mapping | list | tuple | set | frozenset | deque)
    if not container and isinstance(value, _SCALAR_BASES | _OPAQUE):
        return value
    if depth >= _MAX_DEPTH:
        return f"<{type(value).__qualname__} nested past {_MAX_DEPTH} levels: withheld>"
    if not container:
        if _is_error_wrapper(value):
            return f"<{type(value).__qualname__}: input withheld>"
        # an object (a dataclass, a result record) whose repr would print what it holds
        if _holds_input(_attributes(value), walk, depth + 1):
            return f"<{type(value).__qualname__}: input withheld>"
        return value
    if isinstance(value, Mapping):
        if _all_scalar(value.keys()) and _all_scalar(value.values()):
            return value
        pairs = [
            (_withheld(k, walk, depth + 1), _withheld(v, walk, depth + 1))
            for k, v in value.items()
        ]
        if any(
            k is not old_k or v is not old_v
            for (k, v), (old_k, old_v) in zip(pairs, value.items(), strict=True)
        ):
            return dict(pairs)
        return value
    if not isinstance(value, _CONTAINERS) or _all_scalar(value):
        return value
    items = [_withheld(v, walk, depth + 1) for v in value]
    if all(new is old for new, old in zip(items, value, strict=True)):
        return value
    kind = next(t for t in _CONTAINERS if isinstance(value, t))
    return kind(items)


# The headers whose values are credentials or sessions: named in a line, never valued.
_SECRET_HEADERS = frozenset(
    {"set-cookie", "cookie", "authorization", "proxy-authorization", "x-api-key"}
)
# What can carry a header by its name.
_HEADER_HOLDERS = (Mapping, list, tuple, set, frozenset, deque, ItemsView, ValuesView)


def _is_secret_name(name: object) -> bool:
    if isinstance(name, bytes):
        name = name.decode("latin-1")
    return isinstance(name, str) and name.lower() in _SECRET_HEADERS


def _is_secret_pair(item: object) -> bool:
    return (
        isinstance(item, list | tuple) and len(item) == 2 and _is_secret_name(item[0])
    )


def _holds_header(value: object) -> bool:
    """Whether `value`, or a mapping or container inside it, names a secret header: an iterative
    search, each looked at once (what the input walk hands on is bounded). One that cannot be read
    is not cleared."""
    todo = [value]
    seen: dict[int, object] = {}
    while todo:
        item = todo.pop()
        if not isinstance(item, _HEADER_HOLDERS) or id(item) in seen:
            continue
        seen[id(item)] = item
        try:
            if isinstance(item, Mapping):
                if any(_is_secret_name(key) for key in item):
                    return True
                todo.extend(item.values())
            else:
                below = list(item)
                if any(_is_secret_pair(v) for v in below):
                    return True
                todo.extend(below)
        except Exception:  # any error: a value it cannot read is not one it has cleared
            return True
    return False


def _masked(value: object, path: set[int], left: list[int]) -> object:
    """A copy of `value` with every secret header's value withheld. Bounded as the input walk is: a
    cycle is cut, and one nested or spread too far is written as its type."""
    if not isinstance(value, _HEADER_HOLDERS):
        return value
    if id(value) in path:
        return "[...]"
    if len(path) >= _MAX_DEPTH or left[0] <= 0:
        return f"<{type(value).__qualname__}: too much to look through, withheld>"
    left[0] -= 1
    path.add(id(value))
    try:
        if isinstance(value, Mapping):
            return {
                k: _WITHHELD if _is_secret_name(k) else _masked(v, path, left)
                for k, v in value.items()
            }
        items = [
            (v[0], _WITHHELD) if _is_secret_pair(v) else _masked(v, path, left)
            for v in value
        ]
        return tuple(items) if isinstance(value, tuple) else items
    except Exception:  # any error a value raises costs the value, never the line
        return f"<{type(value).__qualname__}: unreadable, withheld>"
    finally:
        path.discard(id(value))


def _without_headers(value: object) -> object:
    """`value` itself unless it names a secret header."""
    return _masked(value, set(), [_MAX_NODES]) if _holds_header(value) else value


def _hide_input(value: object) -> object:
    return _root(value, _Walk(value), 0, 0)


def _hidden_fields(
    fields: dict[str, Any], texts: list[tuple[str, str]]
) -> dict[str, Any]:
    """The caller's fields, each through `_withheld` (a field the JSON line writes with `str()`),
    then each secret header's value withheld, a field named as one included. Fields that are an
    `errors()` entry themselves (`extra=entry`) lose what an entry loses, by name."""
    fields = {k: _without_texts(v, texts) for k, v in fields.items()}
    if _is_error_entry(fields):
        fields = _told(fields)
    if not _all_scalar(fields.values()):
        walk = _Walk(*fields.values())
        fields = {k: _root(v, walk, i, 1) for i, (k, v) in enumerate(fields.items())}
    return cast(dict[str, Any], _without_headers(fields))


def _withhold_input(exc_info: _SysExcInfo) -> _SysExcInfo:
    """`exc_info`, or, when its chain holds a validation error or a driver error, the same frames
    under a message that names the exception type (and a driver error's SQLSTATE and constraint) and
    withholds the text."""
    exc = exc_info[1]
    if exc is None or _hide_input(exc) is exc:
        return exc_info
    kept = RuntimeError(
        f"{type(exc).__qualname__}{_driver_facts(exc)} (message withheld: its chain holds a"
        " validation or database driver error's input, or a server's response)"
    )
    return (RuntimeError, kept, exc_info[2])


def _texts_of(record: logging.LogRecord) -> list[tuple[str, str]]:
    """The texts of each error in the record's own chain that quotes input, longest first, with what
    is written for each: asyncio's "never retrieved" message and `log.exception(f"failed: {err}")`
    hold one as a string, beside the error."""
    top = record.exc_info[1] if record.exc_info else None
    if top is None or _hide_input(top) is top:
        return []
    found: list[tuple[str, str]] = []
    for exc in _chain(top):
        if _quotes_by_class(exc) or any(_found_in((exc.args, _attributes(exc)))):
            for written in (str, repr):
                try:
                    text = written(exc)
                except Exception:  # what cannot be written is in no message
                    continue
                found.append((text, f"<{type(exc).__qualname__}: input withheld>"))
    return sorted(found, key=lambda pair: -len(pair[0]))


def _without_texts(value: object, texts: list[tuple[str, str]]) -> object:
    if isinstance(value, str):
        for text, said in filter(lambda pair: pair[0], texts):
            value = value.replace(text, said)
    return value


class _Withholding(logging.Formatter):
    """A formatter whose line never quotes a validation error's input, for every logger (a server's
    own `Exception in ASGI application` line included): not in a traceback, a `%` argument, an
    `extra=` field or a `log_context` field."""

    def formatException(self, ei: _SysExcInfo) -> str:
        return super().formatException(_withhold_input(ei))

    def message(self, record: logging.LogRecord) -> str:
        """`record.getMessage()`, with each validation error in a `%` argument (or the message), at
        any depth of a list, tuple, set or dict, replaced by its type name, and each `errors()` entry
        written without its `input`: `logger.exception("failed: %s", err)` would print its text."""
        args, msg = record.args, record.msg
        if type(msg) is str and (
            not args or (type(args) is tuple and _all_scalar(args))
        ):
            return record.getMessage()
        walk = _Walk(msg, *args) if isinstance(args, tuple) else _Walk(msg, args)
        safe_msg = _root(msg, walk, 0, 0)
        safe_args = args
        if isinstance(args, tuple):
            hidden = tuple(_root(a, walk, i, 1) for i, a in enumerate(args, start=1))
            if any(new is not old for new, old in zip(hidden, args, strict=True)):
                safe_args = hidden
        elif isinstance(args, Mapping):
            # the one mapping argument of `log("%(e)s", {...})` is itself what `%s` would print
            hidden_map = _root(args, walk, 1, 0)
            if isinstance(hidden_map, Mapping):
                safe_args = hidden_map
            else:
                safe_msg = hidden_map
        safe_msg = _without_headers(safe_msg)
        if isinstance(safe_args, tuple):
            masked = tuple(_without_headers(a) for a in safe_args)
            if any(new is not old for new, old in zip(masked, safe_args, strict=True)):
                safe_args = masked
        else:
            safe_args = cast(Any, _without_headers(safe_args))
        if safe_msg is msg and safe_args is args:
            return record.getMessage()
        clone = copy.copy(record)
        clone.msg = safe_msg
        clone.args = () if safe_msg is not msg else safe_args
        return clone.getMessage()


class JsonFormatter(_Withholding):
    """One JSON object per record: the fixed fields, then `attributes`: the bound context and every
    `extra=` field, each under the name the caller gave it.

    The fixed fields are what an operator needs from one line read on its own: when, how bad, which
    service/version/environment, WHERE in the code (`module`, `function`, `line`, `thread_name`), the
    trace it belongs to (`trace_id`/`span_id`, from OpenTelemetry's logging instrumentation when it is
    installed), and an exception's type beside its traceback."""

    def __init__(
        self,
        service: str,
        version: str,
        environment: str | None = None,
        redact: Redactor | None = None,
    ) -> None:
        super().__init__()
        self.service = service
        self.version = version
        self.environment = environment
        self.redact = redact

    def format(self, record: logging.LogRecord) -> str:
        texts = _texts_of(record)
        line: dict[str, Any] = {
            "timestamp": datetime.fromtimestamp(record.created, UTC)
            .isoformat(timespec="milliseconds")
            .replace("+00:00", "Z"),
            "level": record.levelname,
            "logger": record.name,
            "message": _without_texts(self.message(record), texts),
            "service": self.service,
            "version": self.version,
            "module": record.module,
            "function": record.funcName,
            "line": record.lineno,
            "thread_name": record.threadName,
        }
        if self.environment:
            line["environment"] = self.environment
        attributes = _hidden_fields({**_bound(), **_extras(record)}, texts)
        for otel, ours in _TRACE_FIELDS.items():
            if otel in attributes:
                line[ours] = attributes.pop(otel)
        for ours in _TRACE_FIELDS.values():
            if ours not in line and ours in attributes:
                line[ours] = attributes.pop(ours)
        if record.exc_info:
            line["exception"] = self.formatException(record.exc_info)
            if record.exc_info[0] is not None:
                line["exception_type"] = record.exc_info[0].__qualname__
        if record.stack_info:
            line["stack"] = self.formatStack(record.stack_info)
        line, attributes = _redacted(line, attributes, self.redact, _json_text)
        if attributes:
            line["attributes"] = attributes
        try:
            text = json.dumps(line, default=str, ensure_ascii=False, allow_nan=False)
        except Exception:  # any error a value raises costs the value, never the line
            # A circular structure, a non-string key, NaN/Infinity, or a value whose str() raises:
            # stock logging would still print this record, so it must not be lost here either.
            safe = {str(k): _plain(v) for k, v in line.items() if k != "attributes"}
            if isinstance(line.get("attributes"), Mapping):
                safe["attributes"] = {
                    str(k): _plain(v) for k, v in line["attributes"].items()
                }
            text = json.dumps(safe, ensure_ascii=False)
        if _WORDED[0] in text:
            text = _JSON_STRETCH.sub(lambda m: _unworded(m.group()), text)
        return _encodable(_RESPONSE_JSON.sub(_RESPONSE_WITHHELD, text))


class _Handler(logging.StreamHandler[TextIO]):
    """stdout, and a failure report that never quotes the record.

    A record that cannot be formatted (`log.error("refused", err.errors())`, a message with no place
    for its arguments) fails before anything is withheld or redacted, and stock `handleError` then
    prints its raw message and arguments on stderr. The report names where and why instead."""

    def __init__(self) -> None:
        super().__init__(sys.stdout)

    def handleError(self, record: logging.LogRecord) -> None:
        if logging.raiseExceptions and sys.stderr:
            failure = sys.exc_info()[0]
            # Guarded as the stdlib's own report is: with stdout and stderr both gone (a
            # closed pipe), this write raises, and the log call would raise with it.
            try:
                sys.stderr.write(
                    f"--- Logging error in {record.name} at {record.pathname}:{record.lineno}: "
                    f"{failure.__qualname__ if failure else 'unknown'} "
                    "(record content withheld: its arguments may not fit its message) ---\n"
                )
            except RecursionError:
                raise
            # stderr cannot take the report either: give up, as stdlib's handleError does
            except Exception:
                return


class TextFormatter(_Withholding):
    """`LOG_FORMAT=text`: one readable line for a terminal; context and extras appended as k=v.

    Built from the same fields as the JSON line, and through the same redactor: a developer's
    terminal is still a place personal data must not reach."""

    def __init__(self, redact: Redactor | None = None) -> None:
        super().__init__()
        self.redact = redact

    def format(self, record: logging.LogRecord) -> str:
        # `logger` is there for the redactor (one that scrubs by logger), as in the JSON line; the
        # head below names the logger, so it is not repeated in the tail
        texts = _texts_of(record)
        message = _without_texts(self.message(record), texts)
        line: dict[str, Any] = {"message": message, "logger": record.name}
        if record.exc_info:
            line["exception"] = self.formatException(record.exc_info)
        if record.stack_info:
            line["stack"] = self.formatStack(record.stack_info)
        extras = _extras(record)
        for otel, ours in _TRACE_FIELDS.items():
            if otel in extras:
                line[ours] = extras.pop(otel)
        line, attributes = _redacted(
            line, _hidden_fields({**_bound(), **extras}, texts), self.redact, _str_text
        )
        line.pop("logger", None)
        message = _one_line(str(line.pop("message", "")))
        # A traceback keeps its own lines, each indented under the record's head and with its
        # control characters escaped, so an exception message cannot start a line of its own.
        trace = [
            f"    {_one_line(part)}"
            for k in ("exception", "stack")
            if k in line
            for part in _without_response(str(line.pop(k))).split("\n")
        ]
        head = (
            f"{self.formatTime(record)} {_one_line(str(record.levelname))} "
            f"{_one_line(str(record.name))} {message}"
        )
        tail = " ".join(
            f"{_one_line(_str_text(k)[1])}={_one_line(_str_text(v)[1])}"
            for k, v in [*line.items(), *attributes.items()]
        )
        text = "\n".join([f"{head} {tail}" if tail else head, *trace])
        return _SURROGATE.sub(lambda m: f"\\u{ord(m.group()):04x}", text)


# The code points UTF-8 cannot encode: a `str` holds them only as lone surrogates.
_SURROGATE = re.compile("[\ud800-\udfff]")
# What `json.dumps` leaves raw and a line reader may still break a line at.
_LINE_BREAKS = re.compile("[\x85\u2028\u2029]")
# Every control character but a tab, and the two Unicode line separators: one text line holds none.
_CONTROL = re.compile("[\x00-\x08\x0a-\x1f\x7f-\x9f\u2028\u2029]")


def _encodable(text: str) -> str:
    """A JSON line as UTF-8 carries it: each lone surrogate becomes an escaped backslash and `uXXXX`,
    so the line parses to the six characters of the escape. JSON's own `\\uXXXX` would parse back to
    the surrogate, which some readers refuse (and stop at), and a high one followed by a low one
    would read as the single character they spell. A line separator becomes its JSON escape."""
    text = _SURROGATE.sub(lambda m: f"\\\\u{ord(m.group()):04x}", text)
    return _LINE_BREAKS.sub(lambda m: f"\\u{ord(m.group()):04x}", text)


def _unworded(line: str) -> str:
    """`line` without the input that pydantic's wording of an error or a serializer warning quotes,
    and without the message in front of it where the error's type says that may quote it too."""
    start, end = line.find(_WORDED[0]), line.rfind(_WORDED[1])
    if start < 0 or end < start:
        return line
    head = line[:start]
    kind = _WORDED_TYPE.search(head)
    if kind and not _TEMPLATED_ERRORS.fullmatch(kind[1]):
        head = f"  {_WITHHELD} {kind[0]}"
    return f"{head}{_WORDED[0]}{_WITHHELD}{line[end:]}"


def _without_response(text: str) -> str:
    """`text` without the input pydantic's wording quotes, up to where it starts quoting a server's
    response, and a note that the rest is not written."""
    if _WORDED[0] in text:
        text = "\n".join(map(_unworded, text.split("\n")))
    found = [at for mark in _RESPONSE_MARKS if (at := text.find(mark)) >= 0]
    return f"{text[: min(found)]}{_RESPONSE_WITHHELD}" if found else text


def _one_line(text: str) -> str:
    """`text` on one line of a terminal: each control character but a tab as its escape, and no
    server response. `repr` gives the escape without a codec, whose module would be imported at
    first use, which fails in a process out of file descriptors."""
    return _CONTROL.sub(lambda m: repr(m.group())[1:-1], _without_response(text))


def _extras(record: logging.LogRecord) -> dict[str, Any]:
    """The caller's fields under their own names, plus any attribute a filter or adapter set on the
    record (OpenTelemetry's trace ids, for one)."""
    names = record.__dict__.get(_FIELD_KEYS)
    names = names if isinstance(names, dict) else {}
    own = set(names.values())
    other = {
        k: v
        for k, v in record.__dict__.items()
        if k not in _RECORD_ATTRS
        and k not in _DROPPED
        and k not in own
        and k != _FIELD_KEYS
    }
    # `_DROPPED` applies to the caller's fields too. uvicorn passes `color_message` through
    # `extra=`, so it arrives here, and every uvicorn line would carry ANSI escapes under `attributes`.
    fields = {
        name: record.__dict__[key]
        for name, key in names.items()
        if key in record.__dict__ and name not in _DROPPED
    }
    return {**other, **fields}


def _plain(value: object) -> object:
    """A JSON-safe stand-in for one value that `json.dumps` refused."""
    if value is None or isinstance(value, bool | int | str):
        return value
    if isinstance(value, float):
        return (
            value
            if value == value and value not in (float("inf"), float("-inf"))
            else str(value)
        )
    try:
        return repr(value)
    except Exception:  # any error a value raises costs the value, never the line
        # a broken __repr__ must not lose the log line; object's own repr cannot raise
        return object.__repr__(value)


def _writes_past_the_module(handler: logging.Handler) -> bool:
    """A stream handler that is not this module's and writes to a file or a file descriptor: its
    line would leave the process as bare text the redactor never saw. One that collects in memory
    writes nothing out."""
    if isinstance(handler, _Handler) or not isinstance(handler, logging.StreamHandler):
        return False
    if isinstance(handler, logging.FileHandler):
        return True
    try:
        handler.stream.fileno()
    except Exception:  # no descriptor behind it (`io.StringIO`)
        return False
    return True


# Stock dispatch, for a process whose root logger this module's handler has been taken off.
_stock_call_handlers = logging.Logger.callHandlers


def _call_handlers(self: logging.Logger, record: logging.LogRecord) -> None:
    """`logging.Logger.callHandlers` with one writer: a handler that would write past this module is
    not called, and its logger's records reach this module's handler, `propagate` off or not."""
    root = logging.getLogger()
    ours = [h for h in root.handlers if isinstance(h, _Handler)]
    if not ours:
        _stock_call_handlers(self, record)
        return
    logger: logging.Logger | None = self
    found = skipped = False
    while logger is not None:
        for handler in logger.handlers:
            if _writes_past_the_module(handler):
                skipped = True
                continue
            found = True
            if record.levelno >= handler.level:
                handler.handle(record)
        if logger.propagate:
            logger = logger.parent
        else:
            logger = root if skipped and logger is not root else None
    # where stock logging falls back to `lastResort`, which prints the bare message on stderr
    if not found and record.levelno >= logging.WARNING:
        for handler in ours:
            handler.handle(record)


def _env_levels() -> dict[str, str | int]:
    """`LOG_MODULE_LEVELS` as {logger: level}; anything that is not a JSON object of those is ignored."""
    try:
        parsed = json.loads(os.environ.get("LOG_MODULE_LEVELS") or "{}")
    except ValueError:
        return {}
    if not isinstance(parsed, dict):
        return {}
    return {
        str(k): v
        for k, v in parsed.items()
        if isinstance(v, str | int) and not isinstance(v, bool)
    }


def _level(level: str | int | None) -> int:
    """`level`, else `LOG_LEVEL`, as a number: names in any case, digits, never a startup crash."""
    raw = os.environ.get("LOG_LEVEL", "INFO") if level is None else level
    if isinstance(raw, int):
        return raw
    text = raw.strip().upper()
    if text.isdigit():
        return int(text)
    return logging.getLevelNamesMapping().get(text, logging.INFO)


@contextmanager
def log_context(**fields: Any) -> Iterator[None]:
    """Add `fields` to every line logged inside the block, in this task and the tasks it awaits."""
    token = _context.set({**_bound(), **fields})
    try:
        yield
    finally:
        _context.reset(token)


def configure_logging(
    service: str,
    version: str,
    level: str | int | None = None,
    levels: Mapping[str, str | int] | None = None,
    environment: str | None = None,
    redact: Redactor | None = None,
    trace_ids: TraceIds | None = None,
) -> None:
    """Install the fleet's logging: JSON to stdout, the collision fix, one writer for every logger.

    `level` (else `LOG_LEVEL`) is the root level. `levels` sets individual loggers, for example
    `{"sqlalchemy.engine": "WARNING", "app.services.ingest": "DEBUG"}`: the code's defaults. The
    `LOG_MODULE_LEVELS` environment variable (a JSON object of the same shape) is applied on top,
    so one module can be turned up in production without a deploy. A malformed entry is skipped,
    never a startup crash.

    `environment` (e.g. `settings.environment`: dev, staging, prod) goes on every JSON line, so a line
    copied out of one cluster's logs still says which one it came from.

    `redact` is the repo's redactor, for a service that logs personal data: called on the envelope and,
    separately, on the caller's fields, it returns the dict to write (the module's docstring says what it
    sees, and what is written when it fails).

    `trace_ids` is the tracing module's `current_trace_ids`: every record made inside a span gets
    `trace_id` and `span_id`, unless its `extra=` names `otelTraceID` or `otelSpanID` itself.

    Idempotent: calling it again replaces the handler instead of adding a second one. Each handler it
    replaces is closed, as `logging.config.dictConfig` closes the handlers it replaces.
    """
    # The documented override point (Python docs: "can be overridden in subclasses"), installed on the
    # base class so loggers created before this call, and third-party ones, are covered as well.
    setattr(logging.Logger, _OVERRIDDEN, _make_record)
    setattr(logging.Logger, _DISPATCH, _call_handlers)
    _trace_ids[0] = trace_ids
    formatter: logging.Formatter
    if os.environ.get("LOG_FORMAT", "json").lower() == "text":
        formatter = TextFormatter(redact)
    else:
        formatter = JsonFormatter(service, version, environment, redact)
    handler = _Handler()
    handler.setFormatter(formatter)
    root = logging.getLogger()
    replaced = list(root.handlers)
    root.handlers[:] = [handler]
    for old in replaced:
        old.close()
    root.setLevel(_level(level))
    for name, value in {**(levels or {}), **_env_levels()}.items():
        logging.getLogger(name).setLevel(_level(value))
    # uvicorn/gunicorn install their own text handlers (uvicorn.access does not even propagate); route
    # them through the root handler so their lines are the same JSON as the app's. An access logger
    # the server turned OFF (`--no-access-log`: no handlers, no propagation) stays off: routed to root,
    # it would write every request target, a key in a query string included.
    for name in (
        "uvicorn",
        "uvicorn.error",
        "uvicorn.access",
        "gunicorn",
        "gunicorn.error",
        "gunicorn.access",
    ):
        server = logging.getLogger(name)
        if name.endswith(".access") and not server.handlers and not server.propagate:
            continue
        server.handlers.clear()
        server.propagate = True
