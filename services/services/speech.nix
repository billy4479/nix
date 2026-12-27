{
  lib,
  pkgs,
  ...
}:
let
  name = "speech";
  port = 8000;
in
{
  polpetta.services.${name} = {
    container = {
      id = 38;
      cpus = 1;
      memory = "3g";
      tmpfs = [ "/tmp:size=512m" ];
      entrypoint = [ (lib.getExe' pkgs.speech "speech-server") ];

      environment = {
        SPEECH_HOST = "0.0.0.0";
        SPEECH_PORT = toString port;
        SPEECH_WORK_DIR = "/tmp/speech-jobs";
        SPEECH_JOB_TTL_SECONDS = "3600";
        SPEECH_MAX_JOBS = "64";
        SPEECH_MAX_STORE_BYTES = toString (300 * 1024 * 1024);
        SPEECH_MAX_UPLOAD_BYTES = toString (100 * 1024 * 1024);
        SPEECH_WHISPER_THREADS = "1";
        OMP_NUM_THREADS = "1";
        TMPDIR = "/tmp";
      };
    };

    web = {
      inherit port;
      access = "tailnet-only";
      integrationClients = [ "t3code" ];
      probe.path = "/health";
      nginx.extraConfig = ''
        client_max_body_size 100m;
        proxy_read_timeout 600s;
        proxy_send_timeout 600s;
      '';
    };
  };
}
