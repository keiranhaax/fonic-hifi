#!/usr/bin/env python3
"""Verify the mirrored app/widget contract sources and stored payload compatibility."""

from __future__ import annotations

import argparse
import bisect
import difflib
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile
from typing import Dict, Iterable, Sequence


CONTRACT_FILES = (
    "WidgetConstants.swift",
    "WidgetPlaybackState.swift",
    "WidgetTrackInfo.swift",
)
APP_CONTRACT_ROOT = Path("Fonic HiFi/Shared")
WIDGET_CONTRACT_ROOT = Path("Fonic HiFi Widget/Shared")
APP_SOURCE_ROOT = Path("Fonic HiFi")
WIDGET_SOURCE_ROOT = Path("Fonic HiFi Widget")
# Intent metadata that decides how the system presents, routes and runs an intent.
INTENT_MEMBERS = (
    "title",
    "description",
    "openAppWhenRun",
    "supportedModes",
    "allowedExecutionTargets",
    "parameterSummary",
    "authenticationPolicy",
    "isDiscoverable",
)
# Configuration intents that live only in the widget extension have no app counterpart.
WIDGET_LOCAL_INTENT_PROTOCOLS = {"WidgetConfigurationIntent", "ControlConfigurationIntent"}
LEXICAL_START = re.compile(r'//|/\*|#+/|#*"')
BLOCK_COMMENT_TOKEN = re.compile(r"/\*|\*/")
RAW_STRING_START = re.compile(r'#+"')
DIRECTIVE = re.compile(r"^[ \t]*#(if|elseif|else|endif)\b([^\n]*)", re.MULTILINE)
TYPE_DECLARATION = re.compile(r"\b(struct|class|enum|actor|protocol|extension)\s+(\w+(?:\s*\.\s*\w+)*)([^{]*)\{")
NOT_TYPE_NAMES = {"func", "var", "let", "subscript", "init", "deinit"}
IMPORT_TAIL = re.compile(r"\bimport\s*$")
DECLARATION_KEYWORD = re.compile(r"\b(?:struct|class|enum|actor|protocol|extension|func|var|let|import|typealias|init)\b")
KEYWORD_CONTINUATION = re.compile(r"(?:as[?!]?|is)\b")
STATIC_MEMBER = re.compile(
    r"\bstatic\s+(?:(?:(?:public|internal|fileprivate|private|package)(?:\s*\(\s*set\s*\))?"
    r"|nonisolated(?:\s*\(\s*unsafe\s*\))?|final|override)\s+)*(?:let|var)\s+(\w+)\b"
)
PARAMETER_ATTRIBUTE = re.compile(r"@(?:AppIntents\s*\.\s*)?(?:Parameter|IntentParameter)\b")
ATTRIBUTE = re.compile(r"@\w+(?:\s*\.\s*\w+)*")
PARAMETER_VARIABLE = re.compile(
    r"(?:(?:public|internal|fileprivate|private|package)(?:\s*\(\s*set\s*\))?\s+|nonisolated\s+)*var\s+(`?\w+`?)\s*:"
)
GETTER = re.compile(r"get\s*\{")
RETURN = re.compile(r"return\b")
CODE_PUNCTUATION = re.compile(r" ?([()\[\]{},:.]) ?")
BRACKET_PAIRS = {"(": ")", "[": "]", "{": "}"}
CONTINUATION_CHARACTERS = set(".+-*/%&|^?:=<>")
WHITESPACE = " \t\r\n"
# Direct swiftc invocation under prerelease Xcode otherwise inherits the host OS
# as its minimum target, which can make the toolchain's standard library unloadable.
HOST_DEPLOYMENT_TARGET = "15.0"


class VerificationFailure(RuntimeError):
    """A deterministic contract-verification failure."""


def run_command(
    arguments: Sequence[str],
    *,
    environment: Dict[str, str],
    working_directory: Path | None = None,
) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(
        list(arguments),
        cwd=working_directory,
        env=environment,
        check=False,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        rendered = " ".join(arguments)
        details = "\n".join(part for part in (result.stdout.strip(), result.stderr.strip()) if part)
        raise VerificationFailure(f"Command failed ({result.returncode}): {rendered}\n{details}")
    return result


def selected_swift_compiler(environment: Dict[str, str]) -> Path:
    result = run_command(
        ("/usr/bin/xcrun", "--find", "swiftc"),
        environment=environment,
    )
    compiler = Path(result.stdout.strip())
    if not compiler.is_file():
        raise VerificationFailure(f"xcrun returned an invalid Swift compiler path: {compiler}")
    return compiler


def selected_macos_sdk(environment: Dict[str, str]) -> Path:
    result = run_command(
        ("/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path"),
        environment=environment,
    )
    sdk = Path(result.stdout.strip())
    if not sdk.is_dir():
        raise VerificationFailure(f"xcrun returned an invalid macOS SDK path: {sdk}")
    return sdk


def canonical_parse_tree(
    swiftc: Path,
    source: Path,
    *,
    environment: Dict[str, str],
) -> str:
    result = run_command(
        (str(swiftc), "-frontend", "-dump-parse", str(source)),
        environment=environment,
    )
    tree = result.stdout
    tree = tree.replace(str(source), "<contract>")
    tree = tree.replace(source.name, "<contract>")
    tree = re.sub(r"0x[0-9a-fA-F]+", "<context>", tree)
    tree = re.sub(r"range=\[[^\]]*\]", "range=[<location>]", tree)
    tree = re.sub(r"location=[^ )\]]+", "location=<location>", tree)
    tree = re.sub(r"\bline:\d+:\d+\b", "line:<location>", tree)
    tree = re.sub(r"<contract>:\d+:\d+", "<contract>:<location>", tree)
    return tree.strip()


def verify_semantic_mirrors(
    source_root: Path,
    swiftc: Path,
    *,
    environment: Dict[str, str],
) -> None:
    for filename in CONTRACT_FILES:
        app_source = source_root / APP_CONTRACT_ROOT / filename
        widget_source = source_root / WIDGET_CONTRACT_ROOT / filename
        for source in (app_source, widget_source):
            if not source.is_file():
                raise VerificationFailure(f"Missing contract source: {source}")

        app_tree = canonical_parse_tree(swiftc, app_source, environment=environment)
        widget_tree = canonical_parse_tree(swiftc, widget_source, environment=environment)
        if app_tree == widget_tree:
            continue

        difference = "\n".join(
            difflib.unified_diff(
                app_tree.splitlines(),
                widget_tree.splitlines(),
                fromfile=str(app_source),
                tofile=str(widget_source),
                lineterm="",
            )
        )
        raise VerificationFailure(f"Semantic widget contract drift in {filename}:\n{difference}")


def block_comment_end(text: str, start: int) -> int:
    depth = 0
    for token in BLOCK_COMMENT_TOKEN.finditer(text, start):
        depth += 1 if token.group() == "/*" else -1
        if depth == 0:
            return token.end()
    raise VerificationFailure("Unterminated block comment")


def string_literal_end(text: str, start: int) -> int:
    """End of the string literal at start, including raw, multi-line and interpolated forms."""
    hashes = 0
    while text.startswith("#", start + hashes):
        hashes += 1
    quote = '"""' if text.startswith('"""', start + hashes) else '"'
    closing = quote + "#" * hashes
    escape = "\\" + "#" * hashes
    index = start + hashes + len(quote)
    while index < len(text):
        if text.startswith(escape, index):
            after = index + len(escape)
            index = interpolation_end(text, after) if text.startswith("(", after) else after + 1
        elif text.startswith(closing, index):
            return index + len(closing)
        elif quote == '"' and text[index] == "\n":
            break
        else:
            index += 1
    raise VerificationFailure("Unterminated string literal")


def interpolation_end(text: str, start: int) -> int:
    depth = 0
    index = start
    while index < len(text):
        if text[index] == '"' or RAW_STRING_START.match(text, index):
            index = string_literal_end(text, index)
            continue
        if text[index] == "(":
            depth += 1
        elif text[index] == ")":
            depth -= 1
            if depth == 0:
                return index + 1
        index += 1
    raise VerificationFailure("Unterminated string interpolation")


class SwiftSource:
    """A Swift file with comments removed. The mask keeps only the quotes of each string literal so
    brackets and keywords inside literals never count; literal flags let normalization keep literal
    text exactly. #if branches are recorded so members can be compared branch by branch."""

    def __init__(self, path: Path, text: str) -> None:
        self.path = path
        code: list[str] = []
        mask: list[str] = []
        literal: list[str] = []
        index = 0
        while index < len(text):
            match = LEXICAL_START.search(text, index)
            stop = len(text) if match is None else match.start()
            chunk = text[index:stop]
            code.append(chunk)
            mask.append(chunk)
            literal.append("0" * len(chunk))
            if match is None:
                break
            token = match.group()
            if token == "//":
                newline = text.find("\n", stop)
                index = len(text) if newline == -1 else newline
            elif token.endswith("/"):
                closing = "/" + "#" * (len(token) - 1)
                regex_end = text.find(closing, match.end())
                if regex_end == -1:
                    raise VerificationFailure(f"Unterminated regex literal in {path}")
                index = regex_end + len(closing)
                code.append(text[stop:index])
                mask.append('"' + " " * (index - stop - 2) + '"')
                literal.append("1" * (index - stop))
            elif token == "/*":
                index = block_comment_end(text, stop)
                code.append(" ")
                mask.append(" ")
                literal.append("0")
            else:
                try:
                    index = string_literal_end(text, stop)
                except VerificationFailure as error:
                    raise VerificationFailure(f"{error} in {path}") from None
                code.append(text[stop:index])
                mask.append('"' + " " * (index - stop - 2) + '"')
                literal.append("1" * (index - stop))
        self.code = "".join(code)
        self.mask = "".join(mask)
        self.literal = "".join(literal)
        self.condition_marks = [0]
        self.condition_paths: list[tuple[str, ...]] = [()]
        branches: list[list[str]] = []
        for directive in DIRECTIVE.finditer(self.mask):
            keyword, condition = directive.group(1), " ".join(directive.group(2).split())
            if keyword == "if":
                branches.append([condition])
            elif not branches:
                raise VerificationFailure(f"Unbalanced #{keyword} in {path}")
            elif keyword == "endif":
                branches.pop()
            else:
                branches[-1].append(condition if keyword == "elseif" else "else")
            self.condition_marks.append(directive.end())
            self.condition_paths.append(tuple(" / ".join(branch) for branch in branches))
        if branches:
            raise VerificationFailure(f"Unterminated #if in {path}")

    def condition(self, position: int) -> tuple[str, ...]:
        return self.condition_paths[bisect.bisect_right(self.condition_marks, position) - 1]

    def normalized(self, start: int, end: int) -> str:
        """Collapse whitespace outside string literals and keep literal text exactly."""
        parts = []
        index = start
        while index < end:
            in_literal = self.literal[index] == "1"
            stop = self.literal.find("0" if in_literal else "1", index, end)
            stop = end if stop == -1 else stop
            segment = self.code[index:stop]
            parts.append(segment if in_literal else CODE_PUNCTUATION.sub(r"\1", re.sub(r"\s+", " ", segment)))
            index = stop
        return "".join(parts).strip()


def conditional_key(name: str, condition: tuple[str, ...]) -> str:
    return f"{name} [#if {' > '.join(condition)}]" if condition else name


def skip_whitespace(text: str, index: int, end: int) -> int:
    while index < end and text[index] in WHITESPACE:
        index += 1
    return index


def closing_bracket(mask: str, start: int, context: str) -> int:
    expected: list[str] = []
    for index in range(start, len(mask)):
        character = mask[index]
        if character in BRACKET_PAIRS:
            expected.append(BRACKET_PAIRS[character])
        elif character in ")]}":
            if not expected or expected.pop() != character:
                raise VerificationFailure(f"Unbalanced brackets while reading {context}")
            if not expected:
                return index
    raise VerificationFailure(f"Unterminated declaration while reading {context}")


def bracket_depth(mask: str, start: int, position: int) -> int:
    depth = 0
    for character in mask[start:position]:
        if character in BRACKET_PAIRS:
            depth += 1
        elif character in ")]}":
            depth -= 1
    return depth


def expression_end(mask: str, start: int, end: int) -> int:
    """End of the expression at start: a semicolon, a closing bracket or a line break at depth 0,
    unless the next line continues the expression or this line ends with an operator."""
    depth = 0
    index = start
    while index < end:
        character = mask[index]
        if character in BRACKET_PAIRS:
            depth += 1
        elif character in ")]}":
            if depth == 0:
                return index
            depth -= 1
        elif depth == 0 and character == ";":
            return index
        elif depth == 0 and character == "\n":
            following = skip_whitespace(mask, index, end)
            previous = mask[start:index].rstrip()[-1:]
            if (
                (following < end and mask[following] in CONTINUATION_CHARACTERS)
                or KEYWORD_CONTINUATION.match(mask, following)
                or (previous and previous in CONTINUATION_CHARACTERS)
            ):
                index = following
                continue
            return index
        index += 1
    return end


def computed_value(source: SwiftSource, open_index: int, close_index: int, context: str) -> str:
    """A computed body as its single returned expression when it has one, else the whole body."""
    mask = source.mask
    start = skip_whitespace(mask, open_index + 1, close_index)
    stop = close_index
    while stop > start and mask[stop - 1] in WHITESPACE:
        stop -= 1
    getter = GETTER.match(mask, start)
    if getter:
        inner_close = closing_bracket(mask, getter.end() - 1, context)
        if skip_whitespace(mask, inner_close + 1, close_index) == close_index:
            return computed_value(source, getter.end() - 1, inner_close, context)
    returned = RETURN.match(mask, start)
    if returned:
        start = skip_whitespace(mask, returned.end(), stop)
    if expression_end(mask, start, stop) < stop:
        return source.normalized(open_index, close_index + 1)
    return source.normalized(start, stop)


def member_value(source: SwiftSource, index: int, end: int, context: str) -> str:
    """Initializer or computed body of the declaration whose name ends at index."""
    mask = source.mask
    while index < end:
        character = mask[index]
        if character == "=" and not mask.startswith("==", index):
            value_start = skip_whitespace(mask, index + 1, end)
            return source.normalized(value_start, expression_end(mask, value_start, end))
        if character == "{":
            return computed_value(source, index, closing_bracket(mask, index, context), context)
        if character in "([":
            index = closing_bracket(mask, index, context) + 1
            continue
        if character in "\n;":
            following = skip_whitespace(mask, index, end)
            if following < end and mask[following] in "={":
                index = following
                continue
            return ""
        if character == "}":
            return ""
        index += 1
    return ""


def intent_members(
    source: SwiftSource, start: int, end: int, extra: tuple[str, ...], context: str, members: Dict[str, str]
) -> None:
    for match in STATIC_MEMBER.finditer(source.mask, start, end):
        name = match.group(1)
        if name not in INTENT_MEMBERS or bracket_depth(source.mask, start, match.start()) != 0:
            continue
        value = member_value(source, match.end(), end, f"{context}.{name}")
        if not value:
            raise VerificationFailure(f"Cannot read the value of {context}.{name}")
        key = conditional_key(name, source.condition(match.start()) + extra)
        if key in members:
            raise VerificationFailure(f"{context}.{key} is declared twice")
        members[key] = value


def parameter_type_end(mask: str, index: int, end: int, context: str) -> int:
    """End of a type annotation; a line break inside generic angle brackets does not end it."""
    angle = 0
    while index < end:
        character = mask[index]
        if character in "([":
            index = closing_bracket(mask, index, context) + 1
            continue
        if character == "<":
            angle += 1
        elif character == ">" and mask[index - 1] != "-":
            angle -= 1
        elif character in "={;" or (character == "\n" and angle <= 0):
            return index
        index += 1
    return index


def intent_parameters(
    source: SwiftSource, start: int, end: int, extra: tuple[str, ...], context: str, parameters: list
) -> None:
    mask = source.mask
    for match in PARAMETER_ATTRIBUTE.finditer(mask, start, end):
        if bracket_depth(mask, start, match.start()) != 0:
            continue
        index = skip_whitespace(mask, match.end(), end)
        arguments = ""
        if index < end and mask[index] == "(":
            close = closing_bracket(mask, index, f"{context} @Parameter")
            arguments = source.normalized(index, close + 1)
            index = close + 1
        attributes = []
        while True:
            index = skip_whitespace(mask, index, end)
            attribute = ATTRIBUTE.match(mask, index)
            if attribute is None:
                break
            attribute_end = attribute.end()
            after = skip_whitespace(mask, attribute_end, end)
            if after < end and mask[after] == "(":
                attribute_end = closing_bracket(mask, after, f"{context} attribute") + 1
            attributes.append(source.normalized(index, attribute_end))
            index = attribute_end
        variable = PARAMETER_VARIABLE.match(mask, index)
        if variable is None:
            raise VerificationFailure(f"Cannot read an @Parameter declaration in {context}")
        name = variable.group(1).strip("`")
        type_start = skip_whitespace(mask, variable.end(), end)
        type_end = parameter_type_end(mask, type_start, end, context)
        type_text = source.normalized(type_start, type_end)
        if not type_text:
            raise VerificationFailure(f"Cannot read the type of @Parameter {name} in {context}")
        default = ""
        following = skip_whitespace(mask, type_end, end)
        if following < end and mask[following] == "=":
            value_start = skip_whitespace(mask, following + 1, end)
            default = source.normalized(value_start, expression_end(mask, value_start, end))
        key = conditional_key(name, source.condition(match.start()) + extra)
        parameters.append((key, type_text, arguments, default, tuple(attributes)))


def split_top_level(text: str) -> list[str]:
    parts: list[str] = []
    current: list[str] = []
    depth = 0
    for character in text:
        if character in "<([":
            depth += 1
        elif character in ">)]":
            depth -= 1
        if character == "," and depth == 0:
            parts.append("".join(current))
            current = []
        else:
            current.append(character)
    parts.append("".join(current))
    return [" ".join(part.split()) for part in parts if part.strip()]


def parse_header(header: str) -> tuple[bool, list[str], str]:
    """Whether a type header has generic parameters, the conformances it lists, and its where clause."""
    header = " ".join(header.split())
    generic = header.startswith("<")
    if generic:
        depth = 0
        for index, character in enumerate(header):
            depth += {"<": 1, ">": -1}.get(character, 0)
            if depth == 0:
                header = header[index + 1:].strip()
                break
    where_clause = ""
    where = re.search(r"\bwhere\b", header)
    if where:
        where_clause = re.sub(r"\s*([:,.<>])\s*", r"\1", header[where.end():].strip())
        header = header[:where.start()].strip()
    if not header.startswith(":"):
        return generic, [], where_clause
    names = [re.sub(r"\s*\.\s*", ".", part) for part in split_top_level(header[1:])]
    return generic, [re.sub(r"^AppIntents\.", "", name) for name in names], where_clause


def base_name(name: str) -> str:
    return re.sub(r"<.*", "", name).split(" ")[-1]


def scan_declarations(sources: Iterable[SwiftSource], declarations: Dict[str, dict]) -> None:
    """Record type declarations by qualified name (struct and extensions merged), each conformance
    and body with its #if branch, and protocol inheritance with the branch of each edge."""
    types, protocols = declarations["types"], declarations["protocols"]
    for source in sources:
        scopes: list[tuple[int, str]] = []
        position = 0
        while True:
            match = TYPE_DECLARATION.search(source.mask, position)
            if match is None:
                break
            kind, name, header = match.group(1), re.sub(r"\s+", "", match.group(2)), match.group(3)
            line_start = source.mask.rfind("\n", 0, match.start()) + 1
            if (
                name in NOT_TYPE_NAMES
                or IMPORT_TAIL.search(source.mask[line_start:match.start()])
                or DECLARATION_KEYWORD.search(header)
            ):
                position = match.end(1)
                continue
            position = match.end()
            open_index = match.end() - 1
            close_index = closing_bracket(source.mask, open_index, f"{source.path.name}:{name}")
            while scopes and scopes[-1][0] < match.start():
                scopes.pop()
            qualified = name if kind == "extension" or not scopes else f"{scopes[-1][1]}.{name}"
            scopes.append((close_index, qualified))
            generic, conformances, where_clause = parse_header(header)
            condition = source.condition(match.start())
            if kind == "protocol":
                protocols.setdefault(qualified, []).extend((parent, condition) for parent in conformances)
                continue
            extra = (f"where {where_clause}",) if where_clause and kind == "extension" else ()
            entry = types.setdefault(qualified, {"generic": False, "conformances": set(), "bodies": []})
            entry["generic"] = entry["generic"] or (kind != "extension" and (generic or bool(where_clause)))
            entry["conformances"].update((conformance, condition + extra) for conformance in conformances)
            entry["bodies"].append((source, open_index + 1, close_index, extra))


def leaf_conformances(conformances: Iterable[tuple[str, tuple[str, ...]]], protocols: Dict[str, list]) -> tuple[set, set]:
    """Conformances with protocols declared in the same target replaced by what they inherit, each
    edge keeping its #if branch, and the names of the local protocols passed through."""
    leaves, seen, via = set(), set(), set()
    pending = list(conformances)
    while pending:
        name, condition = pending.pop()
        if (name, condition) in seen:
            continue
        seen.add((name, condition))
        inherited = protocols.get(base_name(name))
        if inherited is None:
            leaves.add((name, condition))
        else:
            via.add(base_name(name))
            pending.extend((parent, condition + parent_condition) for parent, parent_condition in inherited)
    return leaves, via


def new_declarations() -> Dict[str, dict]:
    return {"types": {}, "protocols": {}}


def app_declarations(app_root: Path, names: set) -> Dict[str, dict]:
    """Scan the app files that mention a stub, then the files that declare or extend each protocol
    those intents use."""
    files = sorted(app_root.rglob("*.swift"))
    texts = {path: path.read_text(encoding="utf-8") for path in files}
    declarations = new_declarations()
    scanned: set = set()

    def scan(paths: Iterable[Path]) -> None:
        fresh = [path for path in paths if path not in scanned]
        scanned.update(fresh)
        scan_declarations((SwiftSource(path, texts[path]) for path in fresh), declarations)

    simple_names = {name.split(".")[-1] for name in names}
    scan(path for path in files if any(simple in texts[path] for simple in simple_names))
    searched: set = set()
    while True:
        wanted = set()
        for name in names:
            entry = declarations["types"].get(name)
            if entry:
                wanted.update(base_name(conformance) for conformance, _ in entry["conformances"])
        for parents in declarations["protocols"].values():
            wanted.update(base_name(parent) for parent, _ in parents)
        wanted -= searched
        if not wanted:
            return declarations
        searched |= wanted
        patterns = [
            re.compile(rf"\b(?:protocol|extension)\s+{re.escape(name.split('.')[-1])}\b") for name in wanted
        ]
        scan(path for path in files if any(pattern.search(texts[path]) for pattern in patterns))


def intent_summary(declarations: Dict[str, dict], name: str) -> Dict[str, object]:
    entry = declarations["types"][name]
    if entry["generic"]:
        raise VerificationFailure(f"{name}: generic or constrained intent declarations are not supported")
    members: Dict[str, str] = {}
    parameters: list = []
    for source, start, end, extra in entry["bodies"]:
        context = f"{source.path.name}:{name}"
        intent_members(source, start, end, extra, context, members)
        intent_parameters(source, start, end, extra, context, parameters)
    leaves, via = leaf_conformances(entry["conformances"], declarations["protocols"])
    for protocol in sorted(via):
        defaults: Dict[str, str] = {}
        for source, start, end, extra in declarations["types"].get(protocol, {"bodies": []})["bodies"]:
            intent_members(source, start, end, extra, f"{source.path.name}:{protocol}", defaults)
        members.update({f"{key} (from protocol {protocol})": value for key, value in defaults.items()})
    return {
        "conformances": sorted(conditional_key(conformance, condition) for conformance, condition in leaves),
        "metadata": members,
        "parameters": sorted(parameters),
    }


def verify_intent_stubs(source_root: Path) -> None:
    """Each App Intent the widget declares must match the app intent of the same name: conformances
    (through local protocols), presentation, routing and execution metadata (including defaults from
    local protocol extensions), and @Parameter declarations, compared #if branch by #if branch."""
    widget_root = source_root / WIDGET_SOURCE_ROOT
    app_root = source_root / APP_SOURCE_ROOT
    for root in (widget_root, app_root):
        if not root.is_dir():
            raise VerificationFailure(f"Missing source directory: {root}")

    widget = new_declarations()
    scan_declarations(
        (SwiftSource(path, path.read_text(encoding="utf-8")) for path in sorted(widget_root.rglob("*.swift"))),
        widget,
    )
    stubs = set()
    for name, entry in widget["types"].items():
        leaves, _ = leaf_conformances(entry["conformances"], widget["protocols"])
        names = {base_name(conformance).split(".")[-1] for conformance, _ in leaves}
        if any(leaf.endswith("Intent") for leaf in names) and not names & WIDGET_LOCAL_INTENT_PROTOCOLS:
            stubs.add(name)
    if not stubs:
        raise VerificationFailure(f"No App Intent stubs found under {widget_root}")
    app = app_declarations(app_root, stubs)

    problems = []
    for name in sorted(stubs):
        if name not in app["types"]:
            problems.append(f"{name}: no app declaration with this name under {APP_SOURCE_ROOT}")
            continue
        widget_summary = intent_summary(widget, name)
        app_summary = intent_summary(app, name)
        for label in ("conformances", "metadata", "parameters"):
            if widget_summary[label] != app_summary[label]:
                problems.append(
                    f"{name}: {label} differ (widget {widget_summary[label]!r}, app {app_summary[label]!r})"
                )
    if problems:
        raise VerificationFailure("Widget intent stubs drifted from the app intents:\n" + "\n".join(problems))


def compile_probe(
    swiftc: Path,
    sdk: Path,
    source_root: Path,
    contract_root: Path,
    harness: Path,
    output: Path,
    module_name: str,
    module_cache: Path,
    *,
    environment: Dict[str, str],
) -> None:
    architecture = platform.machine()
    if architecture not in {"arm64", "x86_64"}:
        raise VerificationFailure(f"Unsupported macOS host architecture: {architecture}")

    sources = [str(source_root / contract_root / filename) for filename in CONTRACT_FILES]
    run_command(
        (
            str(swiftc),
            "-sdk",
            str(sdk),
            "-target",
            f"{architecture}-apple-macosx{HOST_DEPLOYMENT_TARGET}",
            "-swift-version",
            "6",
            "-parse-as-library",
            "-module-name",
            module_name,
            "-module-cache-path",
            str(module_cache),
            *sources,
            str(harness),
            "-o",
            str(output),
        ),
        environment=environment,
    )


def isolated_probe_environment(base: Dict[str, str], home: Path, temporary_root: Path) -> Dict[str, str]:
    home.mkdir(parents=True, exist_ok=True)
    environment = base.copy()
    environment["HOME"] = str(home)
    environment["CFFIXED_USER_HOME"] = str(home)
    environment["TMPDIR"] = str(temporary_root)
    return environment


def run_probe(
    executable: Path,
    command: str,
    payload_root: Path,
    *,
    environment: Dict[str, str],
) -> None:
    run_command(
        (str(executable), command, str(payload_root)),
        environment=environment,
    )


def verify_contracts(source_root: Path, fixture_root: Path, *, verbose: bool) -> None:
    script_root = Path(__file__).resolve().parent
    harness = script_root / "widget_contract_fixture_harness.swift"
    if not harness.is_file():
        raise VerificationFailure(f"Missing fixture harness: {harness}")
    if not fixture_root.is_dir():
        raise VerificationFailure(f"Missing frozen fixture directory: {fixture_root}")

    environment = os.environ.copy()
    swiftc = selected_swift_compiler(environment)
    sdk = selected_macos_sdk(environment)
    verify_semantic_mirrors(source_root, swiftc, environment=environment)
    if verbose:
        print("[PASS] mirrored_contracts_have_equivalent_parse_trees", flush=True)
    verify_intent_stubs(source_root)
    if verbose:
        print("[PASS] widget_intent_stubs_match_app_intents", flush=True)

    with tempfile.TemporaryDirectory(prefix="fonic-widget-contracts-") as temporary_directory:
        temporary_root = Path(temporary_directory)
        module_cache = temporary_root / "ModuleCache"
        module_cache.mkdir()
        compile_environment = environment.copy()
        compile_environment["TMPDIR"] = str(temporary_root)

        app_probe = temporary_root / "app-contract-probe"
        widget_probe = temporary_root / "widget-contract-probe"
        compile_probe(
            swiftc,
            sdk,
            source_root,
            APP_CONTRACT_ROOT,
            harness,
            app_probe,
            "FonicAppWidgetContractProbe",
            module_cache,
            environment=compile_environment,
        )
        compile_probe(
            swiftc,
            sdk,
            source_root,
            WIDGET_CONTRACT_ROOT,
            harness,
            widget_probe,
            "FonicExtensionWidgetContractProbe",
            module_cache,
            environment=compile_environment,
        )

        app_payloads = temporary_root / "app-payloads"
        run_probe(
            app_probe,
            "encode-current",
            app_payloads,
            environment=isolated_probe_environment(
                environment,
                temporary_root / "preferences-app-encode",
                temporary_root,
            ),
        )
        run_probe(
            widget_probe,
            "decode-current",
            app_payloads,
            environment=isolated_probe_environment(
                environment,
                temporary_root / "preferences-widget-decode",
                temporary_root,
            ),
        )
        if verbose:
            print("[PASS] app_payloads_decode_with_widget_contract", flush=True)

        widget_payloads = temporary_root / "widget-payloads"
        run_probe(
            widget_probe,
            "encode-current",
            widget_payloads,
            environment=isolated_probe_environment(
                environment,
                temporary_root / "preferences-widget-encode",
                temporary_root,
            ),
        )
        run_probe(
            app_probe,
            "decode-current",
            widget_payloads,
            environment=isolated_probe_environment(
                environment,
                temporary_root / "preferences-app-decode",
                temporary_root,
            ),
        )
        if verbose:
            print("[PASS] widget_payloads_decode_with_app_contract", flush=True)

        for name, probe in (("app", app_probe), ("widget", widget_probe)):
            run_probe(
                probe,
                "decode-v1",
                fixture_root,
                environment=isolated_probe_environment(
                    environment,
                    temporary_root / f"preferences-{name}-legacy",
                    temporary_root,
                ),
            )
        if verbose:
            print("[PASS] frozen_v1_payloads_decode_with_both_contracts", flush=True)


def parse_arguments(arguments: Iterable[str]) -> argparse.Namespace:
    script_root = Path(__file__).resolve().parent
    repository_root = script_root.parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--source-root",
        type=Path,
        default=repository_root,
        help="Repository-shaped root containing both mirrored source directories.",
    )
    parser.add_argument(
        "--fixture-root",
        type=Path,
        default=script_root / "fixtures/widget-contracts/v1",
        help="Directory containing the frozen v1 App Group JSON payloads.",
    )
    parser.add_argument("--verbose", "-v", action="store_true")
    return parser.parse_args(list(arguments))


def main(arguments: Iterable[str] | None = None) -> int:
    options = parse_arguments(sys.argv[1:] if arguments is None else arguments)
    try:
        verify_contracts(
            options.source_root.resolve(),
            options.fixture_root.resolve(),
            verbose=options.verbose,
        )
    except VerificationFailure as error:
        print(f"[FAIL] {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
