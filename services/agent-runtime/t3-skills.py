"""Publish shared instructions and prebuilt skill views to the five native T3 profiles."""

import argparse
import fcntl
import os
import time
from pathlib import Path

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


def publish_instructions(views, source, legacy_source=None):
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
            if destination.is_symlink() and link_path(destination) == source:
                continue
            if (
                legacy_source is not None
                and destination.is_symlink()
                and link_path(destination) == legacy_source
            ):
                temporary = destination.parent / f".link-{destination.name}"
                temporary.unlink(missing_ok=True)
                temporary.symlink_to(source)
                temporary.replace(destination)
                continue
            errors.add(f"{destination}: keeping existing unmanaged instructions")
    return errors


def reconcile(home, profile, shared, browser, machine):
    out_machine = shared / "out" / machine
    # A stable intermediary identifies our links, even after a source disappears
    # or the Nix-store path of the browser skill changes.
    staged = profile / "skill-sources"
    staged.mkdir(parents=True, exist_ok=True)
    desired = {harness: {} for harness in HARNESSES}
    views = roots(home, profile, machine)
    errors = publish_instructions(
        views, shared / "instructions/AGENTS.md", legacy_source=shared / "AGENTS.md"
    )

    if browser and machine == "serverone" and (browser / "SKILL.md").is_file():
        for harness in HARNESSES:
            desired[harness]["agent-browser"] = browser

    for harness in HARNESSES:
        source_dir = out_machine / harness
        if not source_dir.is_dir():
            continue
        for skill in sorted(source_dir.iterdir()):
            if skill.name.startswith(".") or not (skill / "SKILL.md").is_file():
                continue
            if skill.name == "agent-browser":
                errors.add(f"{skill}: name reserved for the package-managed skill")
                continue
            desired[harness][skill.name] = skill

    for harness, root in views.items():
        harness_staged = staged / harness
        harness_staged.mkdir(parents=True, exist_ok=True)
        for name, source in desired[harness].items():
            entry = harness_staged / name
            if entry.is_symlink() and link_path(entry) == source:
                continue
            if entry.exists() and not entry.is_symlink():
                raise ValueError(f"not a managed link: {entry}")
            temporary = harness_staged / f".link-{name}"
            temporary.unlink(missing_ok=True)
            temporary.symlink_to(source, target_is_directory=True)
            temporary.replace(entry)

        root.mkdir(parents=True, exist_ok=True)
        for entry in root.iterdir():
            if not entry.is_symlink():
                continue
            target = link_path(entry)
            if target == harness_staged / entry.name:
                if entry.name not in desired[harness]:
                    entry.unlink()
            elif target == staged / entry.name:
                # Migrate legacy flat staged symlinks to per-harness staging.
                entry.unlink()

        for name in desired[harness]:
            entry = root / name
            if entry.is_symlink() and link_path(entry) == harness_staged / name:
                continue
            try:
                entry.symlink_to(harness_staged / name, target_is_directory=True)
            except FileExistsError:
                errors.add(f"{entry}: keeping existing unmanaged entry")

        for entry in harness_staged.iterdir():
            if (
                not entry.name.startswith(".")
                and entry.is_symlink()
                and entry.name not in desired[harness]
            ):
                entry.unlink()

    for entry in staged.iterdir():
        if not entry.name.startswith(".") and entry.is_symlink():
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
