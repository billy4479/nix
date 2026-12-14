{
  runCommand,
  python3,
  postgresql_16,
  redis,
  affine-server,
}:
let
  postgres = postgresql_16.withPackages (ps: [ ps.pgvector ]);
in
runCommand "affine-server-test"
  {
    nativeBuildInputs = [
      python3
      postgres
      redis
    ];
  }
  # sh
  ''
    export HOME="$TMPDIR/home"
    mkdir -p "$HOME"
    python3 ${./test.py} ${affine-server} ${postgres} ${redis}
    touch "$out"
  ''
