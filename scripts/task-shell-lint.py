#!/usr/bin/env python3
"""Reject literal Task-shell constructs that diverge from bash (issue #1381).

This lexical guard covers every issue-table row's displayed literal spelling.
It does not interpret computed commands/options/formats, quoted command/option
names, or commands nested inside parameter expansions. Quoted heredoc bodies
belong to their receiving interpreter.
"""

import argparse
import re
import sys
from collections import deque
from difflib import SequenceMatcher
from pathlib import Path
from typing import NamedTuple

import yaml
from yaml.nodes import MappingNode, ScalarNode, SequenceNode

WORD = r"""(?:'[^']*'|"(?:\\.|[^"\\])*"|\\[^\n]|[^\s;&|<>()'"\\])+"""
ARGS = rf"(?:{WORD}[ \t]+)*?"
ASSIGN = r"[a-zA-Z_]\w*(?:\+)?="
QUOTED = r"""(?:'[^']*'|"(?:\\.|[^"\\])*")"""
PRINTF = r"\bprintf[ \t]+(?:--[ \t]+)?"


def printf_format(conversion):
    # Consume %% pairs so a literal %%q or %%*s is never a conversion.
    formats = []
    for quote, excluded in (("'", "'"), ('"', '"'), ("", r"""\s;'"|&""")):
        content = (
            rf"(?:%%|%(?!%|{conversion})[^{excluded}%\n]|[^{excluded}%\n])*?"
            rf"%(?:{conversion})"
        )
        formats.append(rf"{quote}{content}[^{excluded}\n]*{quote}")
    return PRINTF + "(?:" + "|".join(formats) + ")"


class Pattern(NamedTuple):
    construct: str
    regex: str
    replacement: str
    reason: str
    context: str = "command"


# Silent rows come first. Each reason describes Task's divergence, not bash's.
PATTERNS = (
    Pattern(
        "backslash in assignment",
        rf"\b{ASSIGN}(?:{QUOTED}|[^\\\s;|&()<>'\"])*\\[^\n]",
        "a quoted assignment",
        "Task keeps unquoted backslashes in assignment values.",
        "assignment",
    ),
    Pattern(
        "backslash in parameter replacement",
        r"\$\{[^/}\n]+(?>//|/)(?:\\.|[^/}\\\n])*/[^}\n]*\\[^}\n]*\}",
        "bash -c or a script",
        "Task keeps replacement-side backslashes, which can break a later eval.",
        "expansion",
    ),
    Pattern(
        "printf -v",
        r"\bprintf[ \t]+-v\b",
        "var=$(printf …)",
        "Task prints -v instead of assigning the result.",
    ),
    Pattern(
        "anchored parameter replacement",
        r"\$\{[^/}\n]+/[#%][^}\n]*\}",
        "case/[[ ]] or sed",
        "Task leaves the value unchanged for /# and /% replacement.",
        "expansion",
    ),
    Pattern(
        "shopt -s extglob",
        rf"\bshopt[ \t]+{ARGS}-s[ \t]+{ARGS}extglob\b",
        "bash -c or a script",
        "Task matches extglob patterns literally.",
    ),
    Pattern(
        "extglob pattern",
        r"(?<![\w$])[@?!*+]\(",
        "bash -c or a script",
        "Task matches extglob patterns literally.",
        "syntax",
    ),
    Pattern(
        "case ;& fallthrough",
        r"(?<!;);&",
        "bash -c or a script",
        "Task stops after the first case arm instead of falling through.",
        "syntax",
    ),
    Pattern(
        "printf %q",
        printf_format(r"[-+ #0]*\d*(?:\.\d+)?q"),
        "${x@Q}",
        "Task rejects the q printf conversion.",
    ),
    Pattern(
        "read -d/-t/-n",
        rf"\bread[ \t]+{ARGS}-[a-zA-Z]*[dtn]",
        "bash -c or a script",
        "Task rejects these read options.",
    ),
    Pattern(
        "trap INT/TERM/ERR",
        rf"\btrap[ \t]+{WORD}[ \t]+{ARGS}(?:SIG)?(?:INT|TERM|ERR)\b",
        "bash -c or a script",
        "Task rejects INT, TERM and ERR trap signal specifications.",
    ),
    Pattern(
        "wait -n",
        rf"\bwait[ \t]+{ARGS}-[a-zA-Z]*n",
        "bash -c or a script",
        "Task rejects wait -n.",
    ),
    Pattern(
        "PIPESTATUS/SECONDS",
        r"\$(?:\{)?(?:PIPESTATUS|SECONDS)\b|\(\([^\n)]*\b(?:PIPESTATUS|SECONDS)\b",
        "bash -c or a script",
        "Task cannot expand these bash special variables.",
        "expansion",
    ),
    Pattern(
        "exec {fd} redirection",
        rf"\bexec[ \t]+{ARGS}\{{[a-zA-Z_]\w*\}}[ \t]*[<>]",
        "bash -c or a script",
        "Task cannot allocate a named file descriptor with exec.",
    ),
    Pattern(
        "coproc",
        r"\bcoproc\b",
        "bash -c or a script",
        "Task does not implement coproc.",
    ),
    Pattern(
        "printf %*",
        printf_format(r"[-+ #0]*\*"),
        "bash -c or a script",
        "Task rejects printf's dynamic field width.",
    ),
    Pattern(
        "set -E",
        rf"\bset[ \t]+{ARGS}-[a-zA-Z]*E",
        "bash -c or a script",
        "Task rejects set -E.",
    ),
    Pattern(
        "disown/ulimit/caller/compgen",
        r"\b(?:disown|ulimit|caller|compgen)\b",
        "bash -c or a script",
        "Task reports these builtins as unsupported.",
    ),
)

HEREDOC = re.compile(
    r"""(?<!<)<<(?!<)(-)?[ \t]*(?:'([^'\n]+)'|"([^"\n]+)"|\\([a-zA-Z_]\w*)|([a-zA-Z_]\w*))"""
)
PREFIX = re.compile(
    rf"\s*(?:(?:if|then|elif|else|do|while|until|!|command|builtin|\{{)\s+|{ASSIGN}[^\s]*\s+)*"
)


def shell_code(text):
    """Mask literal text/comments while preserving offsets and expansions."""
    code = list(text)
    quote = None
    substitutions = []
    backticks = []
    heredocs = deque()
    offset = 0
    masked_until = 0
    for line in text.splitlines(keepends=True):
        heredoc_level = None
        if heredocs:
            delimiter, quoted, tabs, level = heredocs[0]
            candidate = line.rstrip("\r\n")
            if tabs:
                candidate = candidate.lstrip("\t")
            closes = candidate == delimiter
            if closes:
                heredocs.popleft()
                quote = None
            if quoted or closes:
                code[offset : offset + len(line)] = " " * len(line)
                offset += len(line)
                continue
            # Unquoted heredoc text expands variables and substitutions, but
            # literal quote characters do not change its expansion rules.
            heredoc_level = level
            if len(substitutions) + len(backticks) == level:
                quote = '"'
        i = max(offset, masked_until)
        end = offset + len(line)
        while i < end:
            char = text[i]
            if quote != "'" and char == "\\" and i + 1 < end:
                code[i : i + 2] = "  "
                i += 2
                continue
            if (
                quote is None
                and char == "#"
                and (i == 0 or text[i - 1] in " \t\n;|&()")
            ):
                code[i:end] = " " * (end - i)
                break
            if quote is None and (match := HEREDOC.match(text, i)):
                heredocs.append(
                    (
                        next(g for g in match.groups()[1:] if g),
                        bool(match[2] or match[3] or match[4]),
                        bool(match[1]),
                        len(substitutions) + len(backticks),
                    )
                )
                code[i : match.end()] = " " * (match.end() - i)
                i = match.end()
                continue
            if quote != "'" and text.startswith("${", i):
                # Parameter syntax is matched from the original text at its $;
                # its words and quotes are not standalone shell commands.
                depth = 1
                j = i + 2
                while j < len(text) and depth:
                    if text.startswith("${", j):
                        depth += 1
                        j += 2
                        continue
                    if text[j] == "}":
                        depth -= 1
                    j += 1
                code[i + 1 : j] = " " * (j - i - 1)
                masked_until = j
                i = j
                continue
            if quote != "'" and char == "`":
                if backticks:
                    quote = backticks.pop()
                    code[i] = ")"
                else:
                    backticks.append(quote)
                    quote = None
                    code[i] = "("
                i += 1
                continue
            if quote != "'" and text.startswith("$(", i):
                substitutions.append(quote)
                quote = None
                i += 2
                continue
            if quote is None and char == "(" and substitutions:
                substitutions.append(None)
            elif quote is None and char == ")" and substitutions:
                quote = substitutions.pop()
            elif (
                char in "'\""
                and (quote is None or quote == char)
                and heredoc_level != len(substitutions) + len(backticks)
            ):
                quote = char if quote is None else None
                code[i] = " "
            elif quote and not (quote == '"' and char == "$"):
                code[i] = " "
            i += 1
        offset = end
    return "".join(code)


def command_prefix(code, start):
    return re.split(r"[;\n&|()]", code[:start])[-1]


def findings(text):
    code = shell_code(text)
    # A continued command is still one command; keep offsets for diagnostics.
    searchable = text.replace("\\\n", "  ")
    for pattern in PATTERNS:
        for match in re.finditer(pattern.regex, searchable):
            start = match.start()
            if code[start].isspace():
                continue
            prefix = command_prefix(code, start)
            if pattern.context == "command" and not PREFIX.fullmatch(prefix):
                continue
            if pattern.context == "assignment" and not (
                PREFIX.fullmatch(prefix)
                or re.fullmatch(
                    rf"{PREFIX.pattern}(?:export|local|declare|typeset|readonly)\s+.*",
                    prefix,
                )
            ):
                continue
            yield start, pattern


class ShapeError(ValueError):
    def __init__(self, task, node, context, expected):
        super().__init__(
            f"{task}:{node.start_mark.line + 1}: {context}: expected {expected}"
        )


def fields(node, task, context):
    if node is None:
        return {}
    if not isinstance(node, MappingNode):
        raise ShapeError(task, node, context, "a mapping")
    result = {}
    for key, value in node.value:
        if not isinstance(key, ScalarNode):
            raise ShapeError(task, key, context, "scalar mapping keys")
        result[key.value] = value
    return result


def sequence(node, task, context):
    if not isinstance(node, SequenceNode):
        raise ShapeError(task, node, context, "a list")
    return node.value


def shell_string(node, task, context):
    if not isinstance(node, ScalarNode) or node.tag != "tag:yaml.org,2002:str":
        raise ShapeError(task, node, context, "a shell string")
    return task, node


def command_body(node, task, context):
    if isinstance(node, ScalarNode):
        yield shell_string(node, task, context)
        return
    if not isinstance(node, MappingNode):
        raise ShapeError(task, node, context, "a shell string or command mapping")
    command = fields(node, task, context)
    if "cmd" in command:
        yield shell_string(command["cmd"], task, f"{context}.cmd")
    elif "defer" in command:
        yield from command_body(command["defer"], task, f"{context}.defer")
    elif "task" not in command:
        raise ShapeError(task, node, context, "a cmd, defer or task mapping")


def shell_bodies(document):
    def dynamic_values(node, task, context):
        for name, value in fields(node, task, context).items():
            if isinstance(value, MappingNode):
                value_fields = fields(value, task, f"{context}.{name}")
                if "sh" in value_fields:
                    yield shell_string(value_fields["sh"], task, f"{context}.{name}.sh")

    root = fields(document, "<file>", "Taskfile")
    for field in ("vars", "env"):
        yield from dynamic_values(root.get(field), f"<file-{field}>", field)
    for task, node in fields(root.get("tasks"), "<file>", "tasks").items():
        if isinstance(node, ScalarNode):
            yield shell_string(node, task, "task")
            continue
        if isinstance(node, SequenceNode):
            for command in node.value:
                yield from command_body(command, task, "task command")
            continue
        task_fields = fields(node, task, "task")
        if "cmd" in task_fields:
            yield shell_string(task_fields["cmd"], task, "cmd")
        if "cmds" in task_fields:
            for command in sequence(task_fields["cmds"], task, "cmds"):
                yield from command_body(command, task, "cmds item")
        if "status" in task_fields:
            for command in sequence(task_fields["status"], task, "status"):
                yield shell_string(command, task, "status item")
        if "preconditions" in task_fields:
            for condition in sequence(
                task_fields["preconditions"], task, "preconditions"
            ):
                if isinstance(condition, MappingNode):
                    condition_fields = fields(condition, task, "precondition")
                    if "sh" not in condition_fields:
                        raise ShapeError(
                            task, condition, "precondition", "an sh mapping"
                        )
                    condition = condition_fields["sh"]
                yield shell_string(condition, task, "precondition")
        for field in ("vars", "env"):
            yield from dynamic_values(task_fields.get(field), task, field)


def load_document(source):
    # Retain source marks and enforce YAML merge precedence: the first source
    # wins among inherited mappings, and explicit keys override inherited keys.
    document = yaml.compose(source, Loader=yaml.SafeLoader)
    flattened = set()

    def flatten(node):
        if id(node) in flattened:
            return
        inherited = {}
        explicit = []
        for key, value in node.value:
            if key.tag != "tag:yaml.org,2002:merge":
                explicit.append((key, value))
                continue
            sources = value.value if isinstance(value, SequenceNode) else [value]
            for source_node in sources:
                if not isinstance(source_node, MappingNode):
                    raise ShapeError("<file>", source_node, "YAML merge", "a mapping")
                flatten(source_node)
                for source_key, source_value in reversed(source_node.value):
                    if not isinstance(source_key, ScalarNode):
                        raise ShapeError(
                            "<file>", source_key, "YAML merge", "scalar mapping keys"
                        )
                    inherited.setdefault(source_key.value, (source_key, source_value))
        node.value = [*inherited.values(), *explicit]
        flattened.add(id(node))

    pending = [document]
    seen = set()
    while pending:
        node = pending.pop()
        if id(node) in seen:
            continue
        seen.add(id(node))
        if isinstance(node, MappingNode):
            flatten(node)
            pending.extend(value for _, value in node.value)
        elif isinstance(node, SequenceNode):
            pending.extend(node.value)
    return document


def source_lines(node, source):
    # YAML quoting and folding change offsets. Align decoded shell characters
    # with their source so a diagnostic still points at the physical YAML line.
    raw = source[node.start_mark.index : node.end_mark.index]
    lines = [node.start_mark.line + 1] * len(node.value)
    for decoded, original, size in SequenceMatcher(
        None, node.value, raw, autojunk=False
    ).get_matching_blocks():
        line = node.start_mark.line + 1 + raw[:original].count("\n")
        for index in range(decoded, decoded + size):
            lines[index] = line
            line += node.value[index] == "\n"
    return lines


def check(root):
    problems = []
    paths = [root / "Taskfile.yaml", *sorted((root / "taskfiles").glob("*.yaml"))]
    for path in paths:
        relative = path.relative_to(root)
        try:
            source = path.read_text()
            document = load_document(source)
            for task, node in shell_bodies(document):
                lines = source_lines(node, source)
                for offset, pattern in findings(node.value):
                    problems.append(
                        f"{relative}:{task}:{lines[offset]}: {pattern.construct}: "
                        f"use {pattern.replacement}. {pattern.reason}"
                    )
        except ShapeError as error:
            problems.append(f"{relative}:{error}")
        except (OSError, yaml.YAMLError, RecursionError) as error:
            problems.append(f"{relative}:<file>:1: {error}")
    return problems


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", nargs="?", type=Path, default=Path("."))
    args = parser.parse_args()
    problems = check(args.root)
    for problem in problems:
        print(problem, file=sys.stderr)
    return int(bool(problems))


if __name__ == "__main__":
    sys.exit(main())
