"""Publish shared instructions and skills to the five native T3 profiles."""

import argparse
import fcntl
import os
import re
import time
from pathlib import Path

import yaml

HARNESSES = ("pi", "claude-code", "codex", "opencode", "antigravity")
MACHINES = ("serverone", "computerone", "portatilo")


def roots(home, profile, machine):
    server = machine == "serverone"
    return dict(
        zip(
            HARNESSES,
            (
                (home / ".pi/agent" if server else profile / "pi") / "skills",
                (home / ".claude" if server else profile / "claude") / "skills",
                (home / ".codex" if server else profile / "codex") / "skills",
                profile / "opencode/config/opencode/skills",
                (home if server else profile / "antigravity") / ".gemini/config/skills",
            ),
        )
    )


def allowlist(value, choices):
    if value == "all":
        return choices
    values = value if isinstance(value, list) else [value]
    if not all(isinstance(item, str) and item in choices for item in values):
        raise ValueError(f"expected all or a list of {', '.join(choices)}")
    return values


def targets(skill, machine):
    text = (skill / "SKILL.md").read_text(encoding="utf-8-sig")
    match = re.match(
        r"^---[ \t]*\n(.*?)^---[ \t]*(?:\n|$)", text, re.MULTILINE | re.DOTALL
    )
    if not match or match.start() != 0:
        return ()
    # Reject duplicate top-level keys rather than silently accepting the last one.
    node = yaml.compose(match[1], Loader=yaml.SafeLoader)
    if not isinstance(node, yaml.MappingNode):
        raise ValueError("expected a YAML mapping in the skill header")
    for key in ("harness", "machine"):
        if (
            sum(
                isinstance(k, yaml.ScalarNode) and k.value == key for k, _ in node.value
            )
            > 1
        ):
            raise ValueError(f"duplicate {key} field")
    metadata = yaml.safe_load(match[1])
    harnesses = allowlist(metadata.get("harness", []), HARNESSES)
    allowed = allowlist(metadata.get("machine", []), MACHINES)
    return harnesses if machine in allowed else ()


def link_path(link):
    return Path(os.path.abspath(link.parent / os.readlink(link)))


def cleanup_legacy(home, library):
    # The previous setup created symlinks in this shared discovery root.
    # Remove only its aliases, even if a source was subsequently deleted.
    root = home / ".agents/skills"
    if root.is_dir() and not root.is_symlink():
        for entry in root.iterdir():
            if entry.is_symlink() and link_path(entry).parent == library:
                entry.unlink()


def publish_instructions(views, source):
    errors = set()
    for harness, root in views.items():
        if harness == "antigravity":
            destination = root.parent.parent / "GEMINI.md"
        else:
            name = "CLAUDE.md" if harness == "claude-code" else "AGENTS.md"
            destination = root.parent / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        try:
            # Keep the link even if Syncthing has not delivered the file yet.
            destination.symlink_to(source)
        except FileExistsError:
            if not destination.is_symlink() or link_path(destination) != source:
                errors.add(f"{destination}: keeping existing unmanaged instructions")
    return errors


def reconcile(home, profile, shared, browser, machine):
    library = shared / "skills"
    # A stable intermediary identifies our links, even after a source disappears
    # or the Nix-store path of the browser skill changes.
    staged = profile / "skill-sources"
    staged.mkdir(parents=True, exist_ok=True)
    desired = {harness: {} for harness in HARNESSES}
    views = roots(home, profile, machine)
    errors = publish_instructions(views, shared / "AGENTS.md")
    if browser:
        for harness in targets(browser, machine):
            desired[harness]["agent-browser"] = browser
    if library.is_dir():
        for skill in sorted(library.iterdir()):
            if skill.name.startswith(".") or not (skill / "SKILL.md").is_file():
                continue
            if skill.name == "agent-browser":
                errors.add(f"{skill}: name reserved for the package-managed skill")
                continue
            try:
                for harness in targets(skill, machine):
                    desired[harness][skill.name] = skill
            except (OSError, UnicodeError, ValueError, yaml.YAMLError) as exc:
                errors.add(f"{skill}: {exc}")

    for name, source in {
        k: v for view in desired.values() for k, v in view.items()
    }.items():
        entry = staged / name
        if entry.is_symlink() and link_path(entry) == source:
            continue
        if entry.exists() and not entry.is_symlink():
            raise ValueError(f"not a managed link: {entry}")
        temporary = staged / f".link-{name}"
        temporary.unlink(missing_ok=True)
        temporary.symlink_to(source, target_is_directory=True)
        temporary.replace(entry)

    for harness, root in views.items():
        root.mkdir(parents=True, exist_ok=True)
        for entry in root.iterdir():
            if entry.is_symlink() and link_path(entry) == staged / entry.name:
                if entry.name not in desired[harness]:
                    entry.unlink()
        for name in desired[harness]:
            entry = root / name
            if entry.is_symlink() and link_path(entry) == staged / name:
                continue
            try:
                entry.symlink_to(staged / name, target_is_directory=True)
            except FileExistsError:
                errors.add(f"{entry}: keeping existing unmanaged entry")
    active = {name for view in desired.values() for name in view}
    for entry in staged.iterdir():
        if (
            not entry.name.startswith(".")
            and entry.is_symlink()
            and entry.name not in active
        ):
            entry.unlink()
    return errors


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--home", type=Path, required=True)
    parser.add_argument("--profile", type=Path, required=True)
    parser.add_argument("--shared", type=Path, required=True)
    parser.add_argument("--machine", choices=MACHINES, required=True)
    parser.add_argument("--browser", type=Path)
    parser.add_argument("--watch", action="store_true")
    args = parser.parse_args()
    previous = set()
    while True:
        try:
            args.profile.mkdir(parents=True, exist_ok=True, mode=0o700)
            with (args.profile / ".skills.lock").open("a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                if args.machine == "serverone":
                    cleanup_legacy(args.home, args.shared / "skills")
                errors = reconcile(
                    args.home, args.profile, args.shared, args.browser, args.machine
                )
        except (OSError, ValueError) as exc:
            if not args.watch:
                raise
            errors = {str(exc)}
        for error in sorted(errors - previous):
            print(f"t3-skills: {error}", flush=True)
        if not args.watch:
            return
        previous = errors
        # Polling also handles Syncthing's atomic replacements and startup before
        # the source exists. Unchanged links aren't rewritten.
        time.sleep(5)


if __name__ == "__main__":
    main()
