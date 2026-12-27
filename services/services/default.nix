# The complete service set, imported by every host that evaluates
# polpetta.services (serverone runs the containers; the vps only consumes the
# edge DNAT/firewall/dns projection). Keeping a single import list here guarantees

# both hosts always agree on the service set; a service defined but imported
# on only one host would silently lose its vps-side projection.
{
  imports = [
    ../module.nix
    ../agent-config

    ./bind9
    ./syncthing.nix
    ./immich-server.nix
    ./postgresql
    ./immich-ml.nix
    ./immich-redis.nix
    ./qbittorrent.nix

    ./radarr.nix
    ./jackett.nix
    ./sonarr.nix
    ./bazarr.nix
    ./byparr.nix
    ./mircrewrr.nix

    ./jellyfin.nix
    ./seerr.nix

    ./bentopdf.nix
    ./opencloud.nix
    ./searxng
    ./t3code.nix

    ./game-server-runner
    ./lunamultiplayer.nix
    ./calendar-proxy.nix
    ./radicale
    ./laurea.nix
    ./ff.nix
    ./wa-backup.nix
    ./wa-reader.nix
    ./giuoco-del-divertimento.nix
    ./agent-up.nix
    ./quote-bot.nix
    ./speech.nix
    ./yt.nix

    ./affine.nix
    ./affine-valkey.nix
    ./outline.nix
    ./outline-valkey.nix
    ./tsidp.nix
    ./url-shortener.nix
    ./attic.nix

    ./grafana
    ./headscale
    ./headplane
  ];
}
