"""Plan the version and Markdown before building or publishing Rapto."""

import re
import sys
from pathlib import Path


def parse_version(text):
    if not re.fullmatch(r"[0-9]+\.[0-9]+(?:\.[0-9]+)?", text):
        raise ValueError(f"Expected version X.Y or X.Y.Z, got {text!r}")
    return tuple(int(part) for part in text.split("."))


def bump_version(version, bump):
    major, minor, *patch = parse_version(version)
    if bump == "major":
        return f"{major + 1}.0"
    if bump == "minor":
        return f"{major}.{minor + 1}"
    if bump == "patch":
        return f"{major}.{minor}.{patch[0] + 1 if patch else 1}"
    if bump == "none":
        return version
    raise ValueError(f"Unknown version bump: {bump}")


def clean_notes(block):
    """Drop placeholder bullets and headings without items."""
    lines = []
    heading = None
    for line in block.splitlines():
        if line.startswith("## ") or line.strip() == "---":
            break
        if line.startswith("### "):
            heading = line
        elif line.strip() not in ("", "-"):
            if heading:
                if lines:
                    lines.append("")
                lines.append(heading)
                heading = None
            lines.append(line)
    return "\n".join(lines)


def plan(text, version, mode, manual):
    target = parse_version(version)
    next_version = bump_version(version, "minor")
    headers = {}
    for match in re.finditer(r"^## [^\r\n]*", text, re.MULTILINE):
        line = match.group()
        if not line.startswith("## Version "):
            raise ValueError(f"Unexpected release notes heading: {line}")
        label = line[len("## Version "):]
        number = parse_version(label)
        if number in headers:
            raise ValueError(f"Duplicate release notes for {label}")
        # Only the first block can be an unreleased draft. A stale build must
        # never become the latest update in Sparkle or the Homebrew cask.
        if headers and number > target:
            raise ValueError(f"Version {version} predates published version {label}")
        headers[number] = match
    if not headers:
        raise ValueError("No version heading in RELEASE_NOTES.md")

    # A retry may already have the next draft above the exact released block.
    # Never rename that draft or use its notes for a public release.
    first = next(iter(headers.values()))
    selected = headers.get(target)
    if selected and selected.group() != f"## Version {version}":
        raise ValueError(f"Conflicting release notes heading for {version}")
    if selected is None:
        if mode == "public":
            raise ValueError(f"No release notes for {version}")
        selected = first

    notes = manual or clean_notes(text[selected.end():])
    if not notes and mode != "build":
        raise ValueError(f"No release notes for {version}. Fill in the block first.")

    if selected is first and mode != "public":
        newline = "\r\n" if text.startswith("\r\n", first.end()) else "\n"
        title = f"## Version {version}"
        if mode in ("preview", "release"):
            template = [f"## Version {next_version}", "", "### New", "- ", "",
                        "### Improvements", "- ", "", "### Fixes", "- ", "", "---", "", title]
            title = newline.join(template)
        text = text[:first.start()] + title + text[first.end():]
    return notes, text


def main(mode, filename, version, option):
    if mode == "build":
        version = bump_version(version, option)
        option = ""
    path = Path(filename)
    text = path.read_bytes().decode("utf-8")
    notes, updated = plan(text, version, mode, option)
    # The shell passes a staged copy for both write modes.
    if mode in ("build", "release") and updated != text:
        path.write_bytes(updated.encode("utf-8"))
    print(version if mode == "build" else notes)


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (OSError, ValueError) as error:
        sys.exit(f"Release notes: {error}")
