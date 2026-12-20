"""Server-side sortable, filterable report tables.

The site's Content-Security-Policy blocks scripts, so sorting and filtering are driven by query
parameters: ``<prefix>_sort``, ``<prefix>_dir`` and one ``<prefix>_<Column>`` per filter. Each table
uses its own prefix so several tables on one page keep independent state.

Filters: text columns match "contains" (case-insensitive); choice columns match exactly; number
and date columns accept a comparison (``>10``, ``<=5``, ``>=2026-12-01``), a number column also
accepts a plain value (equals, with KB/MB/GB/TB suffixes for sizes) and a date column a partial
date (``2026-12``).
"""
from __future__ import annotations

import re
from dataclasses import dataclass, field
from datetime import date, datetime
from typing import Callable
from urllib.parse import urlencode

# Query parameters that select an export format rather than table state.
EXPORT_ARGS = ("format", "table")
FILTER_MAX = 200
_COMPARISON = re.compile(r"^\s*(>=|<=|>|<|=)?\s*(.+?)\s*$")
_UNITS = {"": 1, "b": 1, "kb": 1024, "mb": 1024 ** 2, "gb": 1024 ** 3, "tb": 1024 ** 4}
_NUMBER = re.compile(r"^(-?\d+(?:\.\d+)?)\s*([kmgt]?b)?$", re.I)


@dataclass(frozen=True)
class Column:
    key: str
    label: str
    kind: str = "text"  # text | number | date | choice: how the column sorts and filters
    fmt: str = "text"  # how the cell renders (see the grid macro in _macros.html)
    labels: dict = field(default_factory=dict)  # display labels for choice values
    order: tuple = ()  # sort order for choice values, e.g. the lifecycle pipeline
    sortable: bool = True
    filterable: bool = True

    @property
    def default_direction(self) -> str:
        return "desc" if self.kind in ("number", "date") else "asc"

    @property
    def numeric(self) -> bool:
        return self.fmt in ("num", "bytes", "failcount", "stagecount")

    @property
    def placeholder(self) -> str:
        if self.kind == "number":
            return "e.g. >1GB" if self.fmt == "bytes" else "e.g. >0"
        if self.kind == "date":
            return "e.g. >=2026-12-01"
        return "Contains…"


@dataclass(frozen=True)
class TableSpec:
    name: str
    prefix: str
    title: str
    columns: tuple
    default_sort: str
    default_direction: str = "desc"
    empty: str = "No rows recorded."
    row_id: str | None = None  # e.g. "run-{RunId}" for in-page anchors
    row_class: Callable | None = None
    review: Callable | None = None  # rows flagged with data-review (see static/branding.js)

    def column(self, key):
        return next((c for c in self.columns if c.key == key), None)


@dataclass
class HeaderCell:
    column: Column
    url: str | None
    active: bool
    direction: str | None


@dataclass
class ChoiceOption:
    value: str
    label: str
    url: str
    selected: bool


@dataclass
class TableView:
    spec: TableSpec
    rows: list
    total: int
    sort: str
    direction: str
    filters: dict
    headers: list
    choices: dict
    form_action: str
    hidden: list
    clear_url: str
    csv_url: str
    print_url: str
    invalid: list = field(default_factory=list)
    # Choice filters are links (scripts are blocked, so a <select> could not apply itself):
    # column key -> [ChoiceOption], plus the link that clears that column's filter.
    choice_links: dict = field(default_factory=dict)
    choice_clear: dict = field(default_factory=dict)

    @property
    def filtered(self) -> bool:
        return bool(self.filters)

    def filter_summary(self) -> str:
        parts = []
        for key, value in self.filters.items():
            col = self.spec.column(key)
            if col.label in self.invalid:
                continue
            if col.kind == "choice":
                parts.append(f"{col.label} = {col.labels.get(value, value)}")
            elif col.kind in ("number", "date") and _COMPARISON.match(value).group(1):
                parts.append(f"{col.label} {value}")
            else:
                parts.append(f"{col.label} {'=' if col.kind == 'number' else 'contains'} {value}")
        return "; ".join(parts)

    def row_id(self, row) -> str | None:
        return self.spec.row_id.format_map(row) if self.spec.row_id else None

    def row_class(self, row) -> str:
        return self.spec.row_class(row) if self.spec.row_class else ""

    def review(self, row) -> bool:
        return bool(self.spec.review(row)) if self.spec.review else False


def text(value) -> str:
    if value is None:
        return ""
    if isinstance(value, bool):
        return "Yes" if value else "No"
    if isinstance(value, datetime):
        return value.strftime("%Y-%m-%d %H:%M:%S")
    if isinstance(value, date):
        return value.isoformat()
    return str(value)


def _number(value):
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


def parse_number(raw: str, sizes: bool = False):
    match = _NUMBER.match(raw.strip())
    if not match or (match.group(2) and not sizes):
        return None
    return float(match.group(1)) * _UNITS[(match.group(2) or "").lower()]


def _compare(left, op: str, right) -> bool:
    return {"=": left == right, ">": left > right, "<": left < right,
            ">=": left >= right, "<=": left <= right}[op]


def make_matcher(column: Column, wanted: str):
    """Return ``row -> bool`` for one filter, or None when the filter text is not valid."""
    if column.kind == "choice":
        return lambda row: text(row.get(column.key)) == wanted
    if column.kind == "number":
        op, operand = _COMPARISON.match(wanted).groups()
        target = parse_number(operand, sizes=column.fmt == "bytes")
        if target is None:
            return None

        def number_match(row):
            value = _number(row.get(column.key))
            return value is not None and _compare(value, op or "=", target)
        return number_match
    if column.kind == "date":
        op, operand = _COMPARISON.match(wanted).groups()
        if op:
            return lambda row: bool(text(row.get(column.key))) and _compare(
                text(row.get(column.key))[:len(operand)], op, operand)
    needle = wanted.casefold()
    return lambda row: needle in text(row.get(column.key)).casefold()


def _sort_key(column: Column):
    def key(row):
        value = row.get(column.key)
        if value is None or value == "":
            return (1, 0, "")
        if column.kind == "number":
            number = _number(value)
            if number is not None:
                return (0, number, "")
        value_text = text(value)
        if column.order:
            index = column.order.index(value_text) if value_text in column.order else len(column.order)
            return (0, index, value_text.casefold())
        return (0, 0, value_text.casefold())
    return key


def build(spec: TableSpec, rows, args, path: str, choices: dict | None = None) -> TableView:
    """Filter and sort ``rows`` from the request ``args`` and build the links for ``spec``."""
    rows = list(rows or [])
    p = spec.prefix
    sortable = {c.key for c in spec.columns if c.sortable}
    sort = args.get(f"{p}_sort")
    if sort not in sortable:
        sort = spec.default_sort
    column = spec.column(sort)
    direction = args.get(f"{p}_dir")
    if direction not in ("asc", "desc"):
        direction = spec.default_direction if sort == spec.default_sort else column.default_direction

    filters, matchers, invalid = {}, [], []
    for col in spec.columns:
        value = (args.get(f"{p}_{col.key}") or "").strip()[:FILTER_MAX]
        if not value or not col.filterable:
            continue
        filters[col.key] = value
        matcher = make_matcher(col, value)
        if matcher is None:
            invalid.append(col.label)
        else:
            matchers.append(matcher)

    choice_values = {}
    for col in spec.columns:
        if col.kind == "choice":
            listed = [str(v) for v in ((choices or {}).get(col.key) or col.order)]
            seen = {text(r.get(col.key)) for r in rows} - {""}
            choice_values[col.key] = listed + sorted(seen - set(listed))

    matched = [r for r in rows if all(m(r) for m in matchers)]
    key = _sort_key(column)
    # Empty values stay last whichever way the column is sorted.
    present = sorted((r for r in matched if key(r)[0] == 0), key=key, reverse=direction == "desc")
    shown = present + [r for r in matched if key(r)[0] == 1]

    state = {k: v for k, v in args.items() if k not in EXPORT_ARGS and k != "page"}

    def url(params, fragment=True):
        query = urlencode({k: v for k, v in params.items() if v not in (None, "")})
        target = f"{path}?{query}" if query else path
        return f"{target}#grid-{spec.name}" if fragment else target

    headers = []
    for col in spec.columns:
        active = col.key == sort
        next_dir = ("asc" if direction == "desc" else "desc") if active else col.default_direction
        link = url(dict(state, **{f"{p}_sort": col.key, f"{p}_dir": next_dir})) if col.sortable else None
        headers.append(HeaderCell(col, link, active, direction if active else None))

    # The filter form submits this table's text filters; everything else, including this table's
    # choice filters (applied by link), travels as hidden fields.
    text_filters = {f"{p}_{c.key}" for c in spec.columns if c.kind != "choice"}
    hidden = [(k, v) for k, v in state.items() if k not in text_filters]
    own_filters = {f"{p}_{c.key}" for c in spec.columns}
    cleared = {k: v for k, v in state.items() if k not in own_filters}
    choice_links, choice_clear = {}, {}
    for col in spec.columns:
        if col.kind != "choice" or not col.filterable:
            continue
        field_name = f"{p}_{col.key}"
        choice_clear[col.key] = url({k: v for k, v in state.items() if k != field_name})
        choice_links[col.key] = [
            ChoiceOption(v, str(col.labels.get(v, v)), url(dict(state, **{field_name: v})), filters.get(col.key) == v)
            for v in choice_values[col.key]]
    return TableView(
        spec=spec, rows=shown, total=len(rows), sort=sort, direction=direction, filters=filters,
        headers=headers, choices=choice_values, form_action=f"{path}#grid-{spec.name}", hidden=hidden,
        clear_url=url(cleared), csv_url=url(dict(state, format="csv", table=spec.name), fragment=False),
        print_url=url(dict(state, format="print", table=spec.name), fragment=False), invalid=invalid,
        choice_links=choice_links, choice_clear=choice_clear,
    )
