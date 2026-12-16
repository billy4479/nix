import os
import runpy
import sys
import tempfile
from pathlib import Path

publisher = runpy.run_path(sys.argv[1])

with tempfile.TemporaryDirectory() as tmp:
    base = Path(tmp)
    shared = base / "agent-config"

    def make_skill(rel_dir, name):
        source = shared / rel_dir / name
        source.mkdir(parents=True, exist_ok=True)
        (source / "SKILL.md").write_text(f"---\nname: {name}\n---\nbody\n")
        (source / "attachment").write_text(name)
        return source

    def link_into_out(source, machines, harnesses):
        for machine in machines:
            for harness in harnesses:
                dest_dir = shared / "out" / machine / harness
                dest_dir.mkdir(parents=True, exist_ok=True)
                target = os.path.relpath(source, dest_dir)
                (dest_dir / source.name).symlink_to(target, target_is_directory=True)

    universal = make_skill("skills", "universal")
    on_server = make_skill("skills", "on-server")
    claude = make_skill("submodules/vendor/skills", "claude-only")
    reserved = make_skill("skills", "agent-browser")

    link_into_out(universal, publisher["MACHINES"], publisher["HARNESSES"])
    link_into_out(on_server, ["serverone"], publisher["HARNESSES"])
    link_into_out(claude, ["computerone", "portatilo"], ["claude-code"])
    link_into_out(reserved, ["serverone"], ["pi"])

    # Dangling symlink in out/ must be ignored safely without error.
    (shared / "out/serverone/pi/dangling").symlink_to("../../../skills/missing")

    browser = base / "packaged-browser"
    browser.mkdir()
    (browser / "SKILL.md").write_text("---\nname: agent-browser\n---\nbody\n")

    def publish(machine, expect_errors=0):
        home = base / machine
        profile = home / ".t3/profiles"
        roots = publisher["roots"](home, profile, machine)
        errors = publisher["reconcile"](home, profile, shared, browser, machine)
        assert len(errors) == expect_errors, errors
        return roots, errors

    instructions = shared / "instructions/AGENTS.md"
    instructions.parent.mkdir(parents=True, exist_ok=True)
    instruction_links = []
    for machine in publisher["MACHINES"]:
        roots, errors = publish(
            machine, expect_errors=1 if machine == "serverone" else 0
        )
        if machine == "serverone":
            assert any("agent-browser" in error for error in errors)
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

    roots, _ = publish("computerone")
    instructions.write_text("Shared instructions\n")
    replacement = shared / "replacement"
    replacement.write_text("Updated instructions\n")
    replacement.replace(instructions)
    for path in instruction_links:
        assert path.read_text() == "Updated instructions\n"
    conflict = roots["claude-code"].parent / "CLAUDE.md"
    conflict.unlink()
    conflict.symlink_to(shared / "AGENTS.md")
    errors = publisher["publish_instructions"](
        roots, instructions, legacy_source=shared / "AGENTS.md"
    )
    assert not errors, errors
    assert conflict.is_symlink() and conflict.readlink() == instructions
    conflict.unlink()
    conflict.write_text("Local instructions\n")
    errors = publisher["publish_instructions"](
        roots, instructions, legacy_source=shared / "AGENTS.md"
    )
    assert len(errors) == 1 and str(conflict) in next(iter(errors))
    assert conflict.read_text() == "Local instructions\n"
    conflict.unlink()

    # Unmanaged directories are preserved, unchanged links keep mtime, and moving
    # a skill between harnesses updates views cleanly.
    local = roots["codex"] / "unmanaged"
    local.mkdir()
    stamp = (roots["pi"] / "universal").lstat().st_mtime_ns
    (shared / "out/computerone/claude-code/claude-only").unlink()
    link_into_out(claude, ["computerone"], ["opencode", "pi"])
    for _ in range(2):
        publish("computerone")
        assert not (roots["claude-code"] / claude.name).is_symlink()
        assert (roots["opencode"] / claude.name).resolve() == claude
        assert (roots["pi"] / claude.name).resolve() == claude
        assert local.is_dir()
        assert (roots["pi"] / "universal").lstat().st_mtime_ns == stamp

    # Legacy flat skill-sources/<name> links migrate cleanly to per-harness links.
    comp_profile = base / "computerone/.t3/profiles"
    legacy_flat = comp_profile / "skill-sources/universal"
    legacy_flat.symlink_to(universal, target_is_directory=True)
    (roots["codex"] / "universal").unlink()
    (roots["codex"] / "universal").symlink_to(legacy_flat, target_is_directory=True)
    publish("computerone")
    assert not legacy_flat.is_symlink()
    assert (roots["codex"] / "universal").resolve() == universal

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
