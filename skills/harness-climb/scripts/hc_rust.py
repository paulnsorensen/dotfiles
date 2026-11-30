"""Rust source facts for the tilth target: where the in-source test module of a file is.

The scan matches brackets and skips comments, strings, and char literals. It
is not a Rust parser. Every doubt gives no span, so the caller treats the
file as production code.
"""

from __future__ import annotations

import re

_GUARD = re.compile(r"^#\[cfg\(test\)\][ \t]*(?://[^\n]*)?$", re.MULTILINE)
_MODULE = re.compile(r"mod tests\s*\{")
_RAW_STRING = re.compile(r'[bc]?r(#*)"')
_CLOSERS = {"{": "}", "[": "]"}


def _quoted_end(text: str, i: int) -> int:
    """The offset after the string that opens with the quote at `i`."""
    i += 1
    while i < len(text) and text[i] != '"':
        i += 2 if text[i] == "\\" else 1
    return i + 1


def _char_end(text: str, i: int) -> int:
    """The offset after the char literal at `i`, or after the quote of a lifetime."""
    if text[i + 1 : i + 2] == "\\":
        end = text.find("'", i + 3)
        return len(text) if end < 0 else end + 1
    return i + 3 if text[i + 2 : i + 3] == "'" else i + 1


def _skip(text: str, i: int) -> int | None:
    """The offset after the comment, string, or char literal that starts at `i`.

    None means that `i` starts none of them.
    """
    if text.startswith("//", i):
        end = text.find("\n", i)
        return len(text) if end < 0 else end
    if text.startswith("/*", i):
        depth, i = 1, i + 2
        while depth and i < len(text):
            if text.startswith("/*", i):
                depth, i = depth + 1, i + 2
            elif text.startswith("*/", i):
                depth, i = depth - 1, i + 2
            else:
                i += 1
        return i
    char = text[i]
    # A string can have the prefix `r`, `b`, `br`, `c`, or `cr`.
    if char in "rbc" and not (i and (text[i - 1].isalnum() or text[i - 1] == "_")):
        raw = _RAW_STRING.match(text, i)
        if raw:
            end = text.find('"' + raw.group(1), raw.end())
            return len(text) if end < 0 else end + 1 + len(raw.group(1))
        if text.startswith(('b"', "b'", 'c"'), i):
            i, char = i + 1, text[i + 1]
    if char == '"':
        return _quoted_end(text, i)
    if char == "'":
        return _char_end(text, i)
    return None


def _close(text: str, start: int) -> int | None:
    """The offset of the bracket that closes the one at `start`, or None."""
    opener, closer = text[start], _CLOSERS[text[start]]
    depth, i = 0, start
    while i < len(text):
        skipped = _skip(text, i)
        if skipped is not None:
            i = skipped
            continue
        if text[i] == opener:
            depth += 1
        elif text[i] == closer:
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return None


def _after_attributes(text: str, i: int) -> int | None:
    """The start of the first line after the attribute lines at `i`, or None.

    A line can hold attributes and a trailing comment only. A line that also
    holds an item takes the guard, so the module after it has no guard.
    """
    while text.startswith("#[", i):
        end = _close(text, i + 1)
        if end is None:
            return None
        line_end = text.find("\n", end)
        line_end = len(text) if line_end < 0 else line_end
        rest = text[end + 1 : line_end].strip()
        if rest.startswith("#["):
            i = text.index("#[", end + 1)
        elif not rest or rest.startswith("//"):
            i = line_end + 1
        else:
            return None
    return i


def _module_after(text: str, first: int) -> tuple[int, int] | None:
    """The span of the `mod tests` block that the guard before offset `first` covers."""
    opened = _after_attributes(text, first)
    module = _MODULE.match(text, opened) if opened is not None else None
    if module is None:
        return None
    close = _close(text, module.end() - 1)
    if close is None:
        return None
    # The span holds whole lines, so nothing but a comment can follow the brace.
    line_end = text.find("\n", close)
    rest = text[close + 1 : len(text) if line_end < 0 else line_end].strip()
    if rest and not rest.startswith("//"):
        return None
    return text.count("\n", 0, first) + 1, text.count("\n", 0, close) + 1


def test_module_span(text: str) -> tuple[int, int] | None:
    """The first and last line of the in-source test module of a Rust file, or None.

    The module is a top-level `mod tests { ... }` behind a `#[cfg(test)]` guard
    line. The span starts on the line after the guard and ends on the line of
    the matching closing brace. A change to the guard line is outside the span.
    A guard inside a string, a comment, or another block does not count.
    """
    depth, i = 0, 0
    while i < len(text):
        skipped = _skip(text, i)
        if skipped is not None:
            i = skipped
            continue
        if depth == 0 and text[i] == "#":
            guard = _GUARD.match(text, i)
            span = _module_after(text, guard.end() + 1) if guard else None
            if span:
                return span
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
        i += 1
    return None
