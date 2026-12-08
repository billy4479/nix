{ pkgs }:
let
  inherit (pkgs) lib;
  python = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);
  root = lib.fileset.toSource {
    root = ./..;
    fileset = lib.fileset.unions [
      ../AGENTS.md
      ../flake.nix
      ../flake
      ../containers
      ../docs
      ../packages
      ../scripts
      ../services
      ../system
      ../tests
      ../user
      ../.agents/skills
    ];
  };
in
pkgs.runCommand "repo-hygiene-test"
  {
    nativeBuildInputs = [
      pkgs.findutils
      pkgs.nixfmt
      python
    ];
  }
  # sh
  ''
    find ${root} -name '*.nix' -print0 | xargs -0 nixfmt --check

    python3 - ${root} <<'PY'
    import os
    import pathlib
    import re
    import sys
    import yaml

    root = pathlib.Path(sys.argv[1])

    # 1. Every packages/<pkg>/update.sh must be executable and wired into default.nix,
    #    and any package referencing make-update-script/updateScript must have an executable update.sh.
    packages_dir = root / "packages"
    for entry in sorted(packages_dir.iterdir()):
        if not entry.is_dir() or entry.name in {"lib", "tests"}:
            continue
        update_sh = entry / "update.sh"
        default_nix = entry / "default.nix"
        has_script = update_sh.exists()
        if has_script:
            assert os.access(update_sh, os.X_OK), f"{entry.name}/update.sh must be executable"
        nix_files = list(entry.glob("*.nix"))
        if nix_files:
            text = "\n".join(p.read_text(encoding="utf-8") for p in nix_files)
            wires_update = "updateScript" in text or "make-update-script" in text
            if has_script:
                assert wires_update, f"{entry.name}: has update.sh but no .nix file wires passthru.updateScript"
            if wires_update:
                assert has_script, f"{entry.name}: wires updateScript but update.sh is missing"

    # 2. Every repo-local skill under .agents/skills/<name>/SKILL.md must have valid frontmatter.
    skills_dir = root / ".agents" / "skills"
    for skill in sorted(skills_dir.iterdir()):
        if not skill.is_dir():
            continue
        skill_md = skill / "SKILL.md"
        assert skill_md.is_file(), f"skill directory {skill.name} is missing SKILL.md"
        text = skill_md.read_text(encoding="utf-8")
        assert text.startswith("---\n"), f"{skill_md}: missing YAML frontmatter"
        _, fm_raw, _ = text.split("---\n", 2)
        fm = yaml.safe_load(fm_raw)
        assert isinstance(fm, dict), f"{skill_md}: frontmatter must be a mapping"
        assert fm.get("name") == skill.name, f"{skill_md}: frontmatter name must match directory {skill.name}"
        assert isinstance(fm.get("description"), str) and fm["description"].strip(), (
            f"{skill_md}: frontmatter description must be a non-empty string"
        )

    # 3. Local markdown links in docs/ and AGENTS.md must resolve to existing paths,
    #    and Nix files must not reference removed docs/*.md paths.
    link_re = re.compile(r"\]\(([^)]+)\)")
    doc_ref_re = re.compile(r"(?<![A-Za-z0-9_/-])docs/[A-Za-z0-9_./-]+\.md")

    md_files = [root / "AGENTS.md"] + sorted((root / "docs").rglob("*.md"))
    for md in md_files:
        text = md.read_text(encoding="utf-8")
        for match in link_re.finditer(text):
            target = match.group(1).split("#", 1)[0].strip()
            if not target or "://" in target or target.startswith("mailto:"):
                continue
            resolved = (md.parent / target).resolve()
            assert resolved.exists(), f"{md.relative_to(root)}: broken local link '{match.group(1)}'"

    for nix_file in sorted(root.rglob("*.nix")):
        text = nix_file.read_text(encoding="utf-8")
        for match in doc_ref_re.finditer(text):
            ref = match.group(0)
            assert (root / ref).is_file(), f"{nix_file.relative_to(root)}: broken doc reference '{ref}'"
    PY

    touch "$out"
  ''
