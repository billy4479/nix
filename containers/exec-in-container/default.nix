{
  lib,
  rustPlatform,
  systemd,
  util-linux,

  allowedContainers,
  containerEnvs ? { },
  containerEnvFiles ? { },
}:
rustPlatform.buildRustPackage {
  pname = "exec-in-container";
  version = "0.1.0";

  src = lib.cleanSource ./.;

  cargoLock.lockFile = ./Cargo.lock;

  env = {
    SYSTEMCTL_PATH = lib.getExe' systemd "systemctl";
    NSENTER_PATH = lib.getExe' util-linux "nsenter";
    ALLOWED_CONTAINERS = lib.concatStringsSep "\n" (
      lib.mapAttrsToList (name: uid: "${name}\t${toString uid}\t5000") allowedContainers
    );
    CONTAINER_ENVS = lib.concatStringsSep "\n" (
      lib.concatLists (
        lib.mapAttrsToList (
          name: envs: lib.mapAttrsToList (key: value: "${name}\t${key}\t${value}") envs
        ) containerEnvs
      )
    );
    CONTAINER_ENV_FILES = lib.concatStringsSep "\n" (
      lib.concatLists (
        lib.mapAttrsToList (name: files: map (path: "${name}\t${toString path}") files) containerEnvFiles
      )
    );
  };

  passthru.allowedContainers = builtins.attrNames allowedContainers;

  meta = {
    description = "Run commands as fixed users inside configured serverone container namespaces";
    license = lib.licenses.mit;
    mainProgram = "exec-in-container";
    platforms = lib.platforms.linux;
  };
}
