# My Nix Flake

## What is it

In this repository lives a Nix Flake which manages 4 NixOS + home-manager systems:
- `computerone` is my main desktop PC.
- `portatilo` is my main laptop.
- `serverone` is my home server and NAS.
- `vps-proxy` is a vps box with very limited compute resources.

You can check the hostname to detect on which system you are running on.
You can ssh into any other system (as an unpriviliged user) by running `ssh <HOSTNAME>`.

## Scope

Deployment of each system and secret management is responsibility of the user only, do not worry about it.

## Local packages

`packages/` contains my personal package collection, sharing the root flake
and `flake.lock`. Keep packaging complexity low and make sure closures contain
only what is actually needed.

Before adding a package, check whether Nixpkgs already provides it. If it does,
notify the user and use its implementation as a reference. Consult the Nixpkgs
manual for the relevant language, framework, toolkit, or build system.

Build local packages with `nix build .#<package>` and their `passthru.tests`
where provided. Update them with `./packages/update.sh [<package> ...]`.

## Style

When you need to embed another language in a nix file (for example for writing shell scripts or lua configs) you should annotate which language you're using:
```nix

{
  aShellScript = # sh
    ''
      echo hi
    '';
  aLuaConfig = # lua
    ''
      function hello()
          print("hello")
      end
    '';
}
```

## Checks and inspection

- Run flake checks (including formatting, package/skill hygiene, and server security policy) with:
  `nix build --no-link .#checks.x86_64-linux.repo-hygiene .#checks.x86_64-linux.server-policy`
- Inspect the live `serverone` container ID/IP/domain/override table with:
  `cat "$(nix build --no-link --print-out-paths .#container-map)"`

## Documentation

Documentation lives in the `docs` folder, consult it only if you think it might be relevant to your current task.
Make sure you keep the docs up to date.
