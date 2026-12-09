#!/usr/bin/env python3
"""Verify the mirrored app/widget contract sources and stored payload compatibility."""

from __future__ import annotations

import argparse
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
# Intent metadata that decides how the system presents and routes an intent.
INTENT_MEMBERS = (
    "title",
    "description",
    "openAppWhenRun",
    "supportedModes",
    "parameterSummary",
    "authenticationPolicy",
    "isDiscoverable",
)
# Configuration intents that live only in the widget extension have no app counterpart.
WIDGET_LOCAL_INTENT_PROTOCOLS = {"WidgetConfigurationIntent", "ControlConfigurationIntent"}
TYPE_DECLARATION = re.compile(r"\b(?:struct|extension)\s+(\w+)\b([^{]*)\{")
STATIC_MEMBER = re.compile(r"\bstatic\s+(?:let|var)\s+(\w+)\b")
PARAMETER_ATTRIBUTE = re.compile(r"@Parameter\b")
PARAMETER_VARIABLE = re.compile(
    r"\s*(?:@\w+\s*)*(?:(?:public|internal|fileprivate|private)\s+)?var\s+(\w+)\s*:"
)
BRACKET_PAIRS = {"(": ")", "[": "]", "{": "}"}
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


def strip_comments(text: str) -> tuple[str, str]:
    """Remove Swift comments. Return the code and a same-length mask whose string literal
    contents are blanked, so brackets inside strings do not count."""
    code: list[str] = []
    mask: list[str] = []
    index, length = 0, len(text)
    while index < length:
        if text.startswith("//", index):
            end = text.find("\n", index)
            index = length if end == -1 else end
            continue
        if text.startswith("/*", index):
            depth = 0
            while index < length:
                if text.startswith("/*", index):
                    depth += 1
                    index += 2
                elif text.startswith("*/", index):
                    depth -= 1
                    index += 2
                    if depth == 0:
                        break
                else:
                    index += 1
            code.append(" ")
            mask.append(" ")
            continue
        if text[index] == '"':
            delimiter = '"""' if text.startswith('"""', index) else '"'
            end = index + len(delimiter)
            while end < length and not text.startswith(delimiter, end):
                if delimiter == '"' and text[end] == "\n":
                    break
                end += 2 if text[end] == "\\" else 1
            end = min(end + len(delimiter), length)
            literal = text[index:end]
            code.append(literal)
            mask.append(literal[0] + " " * (len(literal) - 2) + literal[-1] if len(literal) >= 2 else " ")
            index = end
            continue
        code.append(text[index])
        mask.append(text[index])
        index += 1
    return "".join(code), "".join(mask)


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


def bracket_depth(mask: str, end: int) -> int:
    depth = 0
    for character in mask[:end]:
        if character in BRACKET_PAIRS:
            depth += 1
        elif character in ")]}":
            depth -= 1
    return depth


def expression_end(mask: str, start: int) -> int:
    """End of an expression that starts at `start`: a newline or closing bracket at depth 0."""
    depth = 0
    for index in range(start, len(mask)):
        character = mask[index]
        if character in BRACKET_PAIRS:
            depth += 1
        elif character in ")]}":
            if depth == 0:
                return index
            depth -= 1
        elif character in "\n;" and depth == 0:
            return index
    return len(mask)


def normalized(source: str) -> str:
    collapsed = re.sub(r"\s+", " ", source).strip()
    return re.sub(r"\s*([()\[\],:])\s*", r"\1", collapsed)


def skip_whitespace(mask: str, index: int) -> int:
    while index < len(mask) and mask[index].isspace():
        index += 1
    return index


def member_value(code: str, mask: str, start: int, context: str) -> str:
    """Initializer or computed body of a declaration whose name ends at `start`."""
    index = start
    while index < len(mask):
        character = mask[index]
        if character == "=" and not mask.startswith("==", index):
            value_start = skip_whitespace(mask, index + 1)
            return normalized(code[value_start:expression_end(mask, value_start)])
        if character == "{":
            return normalized(code[index:closing_bracket(mask, index, context) + 1])
        if character in "([":
            index = closing_bracket(mask, index, context) + 1
            continue
        if character in "\n;}":
            return ""
        index += 1
    return ""


def intent_members(code: str, mask: str, context: str) -> Dict[str, str]:
    members: Dict[str, str] = {}
    for match in STATIC_MEMBER.finditer(mask):
        name = match.group(1)
        if name not in INTENT_MEMBERS or bracket_depth(mask, match.start()) != 0:
            continue
        value = member_value(code, mask, match.end(), f"{context}.{name}")
        if not value:
            raise VerificationFailure(f"Cannot read the value of {context}.{name}")
        members[name] = value
    return members


def intent_parameters(code: str, mask: str, context: str) -> list[tuple[str, str, str, str]]:
    parameters = []
    for match in PARAMETER_ATTRIBUTE.finditer(mask):
        if bracket_depth(mask, match.start()) != 0:
            continue
        index = skip_whitespace(mask, match.end())
        arguments = ""
        if index < len(mask) and mask[index] == "(":
            close = closing_bracket(mask, index, f"{context} @Parameter")
            arguments = normalized(code[index:close + 1])
            index = close + 1
        variable = PARAMETER_VARIABLE.match(mask, index)
        if variable is None:
            raise VerificationFailure(f"Cannot read an @Parameter declaration in {context}")
        type_start = variable.end()
        type_end = type_start
        while type_end < len(mask) and mask[type_end] not in "=\n{;":
            type_end = closing_bracket(mask, type_end, context) + 1 if mask[type_end] in "([" else type_end + 1
        default = ""
        if type_end < len(mask) and mask[type_end] == "=":
            value_start = skip_whitespace(mask, type_end + 1)
            default = normalized(code[value_start:expression_end(mask, value_start)])
        parameters.append((variable.group(1), normalized(code[type_start:type_end]), arguments, default))
    return parameters


def conformance_list(clause: str) -> list[str]:
    clause = clause.strip()
    if clause.startswith("<"):
        clause = clause[clause.find(">") + 1:].strip() if ">" in clause else ""
    if not clause.startswith(":"):
        return []
    clause = re.split(r"\bwhere\b", clause[1:])[0]
    return [normalized(part) for part in clause.split(",") if part.strip()]


def intent_declarations(sources: Iterable[Path], names: set[str] | None) -> Dict[str, Dict[str, object]]:
    """Merge struct and extension declarations per type: conformances, intent metadata, @Parameters."""
    declarations: Dict[str, Dict[str, object]] = {}
    for source in sources:
        text = source.read_text(encoding="utf-8")
        if names is None and "Intent" not in text:
            continue
        if names is not None and not any(re.search(rf"\b(?:struct|extension)\s+{name}\b", text) for name in names):
            continue
        code, mask = strip_comments(text)
        for match in TYPE_DECLARATION.finditer(mask):
            name = match.group(1)
            if names is not None and name not in names:
                continue
            context = f"{source.name}:{name}"
            open_index = match.end() - 1
            close_index = closing_bracket(mask, open_index, context)
            body_code = code[open_index + 1:close_index]
            body_mask = mask[open_index + 1:close_index]
            entry = declarations.setdefault(name, {"conformances": set(), "members": {}, "parameters": []})
            entry["conformances"].update(conformance_list(match.group(2)))
            for member, value in intent_members(body_code, body_mask, context).items():
                if member in entry["members"]:
                    raise VerificationFailure(f"{name}.{member} is declared twice")
                entry["members"][member] = value
            entry["parameters"].extend(intent_parameters(body_code, body_mask, context))
    return declarations


def verify_intent_stubs(source_root: Path) -> None:
    """Each App Intent the widget declares must match the app intent of the same name: merged
    conformances, routing and presentation metadata, and @Parameter declarations."""
    widget_root = source_root / WIDGET_SOURCE_ROOT
    app_root = source_root / APP_SOURCE_ROOT
    for root in (widget_root, app_root):
        if not root.is_dir():
            raise VerificationFailure(f"Missing source directory: {root}")

    widget_declarations = intent_declarations(sorted(widget_root.rglob("*.swift")), None)
    stubs = {
        name: entry
        for name, entry in widget_declarations.items()
        if any(conformance.endswith("Intent") for conformance in entry["conformances"])
        and not entry["conformances"] & WIDGET_LOCAL_INTENT_PROTOCOLS
    }
    if not stubs:
        raise VerificationFailure(f"No App Intent stubs found under {widget_root}")
    app_declarations = intent_declarations(sorted(app_root.rglob("*.swift")), set(stubs))

    problems = []
    for name, stub in sorted(stubs.items()):
        app_intent = app_declarations.get(name)
        if app_intent is None:
            problems.append(f"{name}: no app declaration with this name under {APP_SOURCE_ROOT}")
            continue
        comparisons = (
            ("conformances", sorted(stub["conformances"]), sorted(app_intent["conformances"])),
            ("metadata", stub["members"], app_intent["members"]),
            ("parameters", sorted(stub["parameters"]), sorted(app_intent["parameters"])),
        )
        for label, widget_value, app_value in comparisons:
            if widget_value != app_value:
                problems.append(f"{name}: {label} differ (widget {widget_value!r}, app {app_value!r})")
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
