import runpy
import sys
import tempfile
from pathlib import Path

publisher = runpy.run_path(sys.argv[1])

with tempfile.TemporaryDirectory() as tmp:
    base = Path(tmp)
    shared = base / "agent-config"

    def skill(name, fields):
        source = shared / "skills" / name
        source.mkdir(parents=True, exist_ok=True)
        (source / "SKILL.md").write_text(f"---\nname: {name}\n{fields}\n---\nbody\n")
        (source / "attachment").write_text(name)
        return source

    skill("universal", "harness: all\nmachine: all")
    skill("on-server", "harness: all\nmachine: serverone")
    claude = skill(
        "claude-only", "harness: claude-code\nmachine: [computerone, portatilo]"
    )
    skill("no-machine", "harness: all")
    skill("no-harness", "machine: all")
    invalid = skill("invalid", "harness: [pi, invalid]\nmachine: all")
    duplicate = skill("duplicate", "harness: pi\nharness: all\nmachine: all")
    browser = skill("agent-browser", "harness: all\nmachine: serverone")
    browser.rename(base / "packaged-browser")
    browser = base / "packaged-browser"

    def publish(machine):
        home = base / machine
        profile = home / ".t3/profiles"
        roots = publisher["roots"](home, profile, machine)
        errors = publisher["reconcile"](home, profile, shared, browser, machine)
        assert len(errors) == 2, errors
        assert any(str(invalid) in error for error in errors)
        assert any(str(duplicate) in error for error in errors)
        return roots

    instructions = shared / "AGENTS.md"
    instruction_links = []
    for machine in publisher["MACHINES"]:
        roots = publish(machine)
        home = base / machine
        profile = home / ".t3/profiles"
        server = machine == "serverone"
        paths = [
            (home / ".pi/agent" if server else profile / "pi") / "AGENTS.md",
            (home / ".claude" if server else profile / "claude") / "CLAUDE.md",
            (home / ".codex" if server else profile / "codex") / "AGENTS.md",
            profile / "opencode/config/opencode/AGENTS.md",
            (home if server else profile / "antigravity") / ".gemini/GEMINI.md",
        ]
        for path in paths:
            assert path.is_symlink() and path.readlink() == instructions
        instruction_links.extend(paths)
        for harness, root in roots.items():
            expected = {"universal"}
            if machine == "serverone":
                expected.update(["on-server", "agent-browser"])
            elif harness == "claude-code":
                expected.add("claude-only")
                assert (root / "claude-only/attachment").read_text() == "claude-only"
            assert {entry.name for entry in root.iterdir()} == expected

    roots = publish("computerone")
    instructions.write_text("Shared instructions\n")
    replacement = shared / "replacement"
    replacement.write_text("Updated instructions\n")
    replacement.replace(instructions)
    for path in instruction_links:
        assert path.read_text() == "Updated instructions\n"
    conflict = roots["claude-code"].parent / "CLAUDE.md"
    conflict.unlink()
    conflict.write_text("Local instructions\n")
    errors = publisher["publish_instructions"](roots, instructions)
    assert len(errors) == 1 and str(conflict) in next(iter(errors))
    assert conflict.read_text() == "Local instructions\n"
    conflict.unlink()

    local = roots["codex"] / "unmanaged"
    local.mkdir()
    stamp = (roots["pi"] / "universal").lstat().st_mtime_ns
    skill("claude-only", "harness: [opencode, pi]\nmachine: computerone")
    for _ in range(2):
        publish("computerone")
        assert not (roots["claude-code"] / claude.name).is_symlink()
        assert (roots["opencode"] / claude.name).resolve() == claude
        assert (roots["pi"] / claude.name).resolve() == claude
        assert local.is_dir()
        assert (roots["pi"] / "universal").lstat().st_mtime_ns == stamp
    (claude / "SKILL.md").unlink()
    publish("computerone")
    assert not (roots["opencode"] / claude.name).is_symlink()

    home = base / "serverone"
    legacy = home / ".agents/skills"
    legacy.mkdir(parents=True)
    (legacy / "dangling").symlink_to(shared / "skills/dangling")
    (legacy / "user-skill").mkdir()
    publisher["cleanup_legacy"](home, shared / "skills")
    assert not (legacy / "dangling").is_symlink()
    assert (legacy / "user-skill").is_dir()
