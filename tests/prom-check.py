#!/usr/bin/env python3
"""Check that the standard input is in the text format of Prometheus, as a textfile collector
takes it. Exit 0 when it is; else print what is wrong and exit 1.

Stricter than the format on purpose: each family has its HELP and TYPE lines before its
samples, in one block, and no series comes twice.
"""
import re
import sys

NAME = r"[a-zA-Z_:][a-zA-Z0-9_:]*"
LABEL = r'[a-zA-Z_][a-zA-Z0-9_]*="(?:[^"\\\n]|\\\\|\\"|\\n)*"'
SAMPLE = re.compile(r"^(%s)(?:\{(%s(?:,%s)*)?\})? (\S+)$" % (NAME, LABEL, LABEL))
COMMENT = re.compile(r"^# (HELP|TYPE) (%s) (.+)$" % NAME)
TYPES = ("counter", "gauge", "histogram", "summary", "untyped")


def check(text):
    if text and not text.endswith("\n"):
        return "the last line does not end"
    typed, helped, done, series, current = set(), set(), set(), set(), None
    for number, line in enumerate(text.split("\n")[:-1], 1):
        where = "line %d: " % number
        if line == "":
            continue
        if line.startswith("#"):
            match = COMMENT.match(line)
            if not match:
                return where + "not a HELP or TYPE line"
            kind, name, rest = match.groups()
            if name in done:
                return where + "%s comes after other families" % name
            if kind == "TYPE":
                if rest not in TYPES:
                    return where + "unknown type " + rest
                if name in typed:
                    return where + "a second TYPE for " + name
                typed.add(name)
            else:
                if name in helped:
                    return where + "a second HELP for " + name
                helped.add(name)
            if current not in (None, name):
                done.add(current)
            current = name
            continue
        match = SAMPLE.match(line)
        if not match:
            return where + "not a sample"
        name, labels, value = match.groups()
        if name not in typed or name not in helped:
            return where + "%s has no HELP and TYPE before it" % name
        if name != current:
            return where + "%s is not with its family" % name
        try:
            float(value)
        except ValueError:
            return where + "not a number: " + value
        if (name, labels) in series:
            return where + "this series comes twice"
        series.add((name, labels))
    if not series:
        return "no sample"
    return None


if __name__ == "__main__":
    error = check(sys.stdin.buffer.read().decode("utf-8"))
    if error:
        print(error)
        sys.exit(1)
