{
  lib,
  dockerTools,
  coreutils,
  buildEnv,
  symlinkJoin,
  writeTextDir,
  name,
  container,
}:
let
  user = container.userName;
  uid = toString container.uid;
  ip = "10.0.1.${toString container.id}";
  home = container.environment.HOME or "/var/empty";
  shell = container.environment.SHELL or "/bin/sh";
  identity = symlinkJoin {
    name = "${name}-container-identity";
    paths = [
      (writeTextDir "etc/passwd" ''
        root:x:0:0:root:/root:${shell}
        ${user}:x:${uid}:5000:User for container ${name}:${home}:${shell}
        nobody:x:65534:65534:nobody:/nonexistent:/bin/sh
      '')
      (writeTextDir "etc/group" ''
        root:x:0:
        containers:x:5000:${user}
        nogroup:x:65534:
      '')
      (writeTextDir "etc/nsswitch.conf" ''
        passwd: files
        group: files
        hosts: files dns
      '')
      (writeTextDir "etc/hosts" ''
        127.0.0.1 localhost
        ::1 localhost
        ${ip} ${name}
      '')
    ];
  };
in
buildEnv {
  name = "${name}-container-root";
  # Explicit application packages take precedence over the shared defaults.
  paths =
    map lib.lowPrio [
      dockerTools.binSh
      dockerTools.caCertificates
      coreutils
      identity
    ]
    ++ container.copyToRoot;
  pathsToLink = [ "/" ];
  passthru = { inherit identity; };
}
