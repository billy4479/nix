{
  lib,
  stdenvNoCC,
  fetchurl,
  makeWrapper,
  runCommand,
  python3,
  whisper-cpp,
  espeak-ng,
  ffmpeg-headless,
}:
let
  whisperModel = fetchurl {
    url = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin";
    hash = "sha256-OUIhcJzVrR9AxG5gMcphvOiJMebgiMGIKUxtWlX/p+I=";
  };

  kokoroModel = fetchurl {
    url = "https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/kokoro-v1.0.onnx";
    hash = "sha256-fV347PfUsYeAFaMmhgU/0O6+K8N3I0YIdkzA7zY2psU=";
  };

  kokoroVoices = fetchurl {
    url = "https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/voices-v1.0.bin";
    hash = "sha256-vKYQuDCOjZnzLm/kGX5+wBZ5Jk7+0MrJFA/pwp8fv30=";
  };

  serverPython = python3.withPackages (p: [
    p.fastapi
    p.uvicorn
    p.python-multipart
    p.pydantic
  ]);

  ttsPython = python3.withPackages (p: [
    p.numpy
    p.onnxruntime
    p.phonemizer
    p.soundfile
  ]);

  testPython = python3.withPackages (p: [
    p.fastapi
    p.httpx
    p.python-multipart
    p.pydantic
    p.uvicorn
  ]);

  sources = lib.fileset.toSource {
    root = ./.;
    fileset = ./speech_service;
  };

  cli = stdenvNoCC.mkDerivation {
    pname = "speech-cli";
    version = "0.1.0";
    src = lib.fileset.toSource {
      root = ./speech_service;
      fileset = ./speech_service/cli.py;
    };

    buildInputs = [ python3 ];

    installPhase = # sh
      ''
        runHook preInstall
        install -Dm755 cli.py "$out/bin/speech"
        runHook postInstall
      '';

    meta = {
      description = "Stdlib-only CLI for the polpetta speech STT/TTS service";
      mainProgram = "speech";
    };
  };
in
stdenvNoCC.mkDerivation {
  pname = "speech";
  version = "0.1.0";
  src = sources;

  nativeBuildInputs = [ makeWrapper ];

  installPhase = # sh
    ''
      runHook preInstall
      mkdir -p "$out/lib/speech" "$out/bin"
      cp -r speech_service "$out/lib/speech/"

      makeWrapper ${ttsPython}/bin/python3 "$out/bin/speech-tts-worker" \
        --add-flags "-m speech_service.tts_worker" \
        --set PYTHONPATH "$out/lib/speech" \
        --set PHONEMIZER_ESPEAK_LIBRARY "${espeak-ng}/lib/libespeak-ng.so" \
        --set ESPEAK_DATA_PATH "${espeak-ng}/share/espeak-ng-data" \
        --set OMP_NUM_THREADS "1" \
        --set ORT_NUM_THREADS "1"

      makeWrapper ${serverPython}/bin/python3 "$out/bin/speech-server" \
        --add-flags "-m speech_service.server" \
        --set PYTHONPATH "$out/lib/speech" \
        --set-default SPEECH_WHISPER_BIN "${whisper-cpp}/bin/whisper-cli" \
        --set-default SPEECH_WHISPER_MODEL "${whisperModel}" \
        --set-default SPEECH_KOKORO_MODEL "${kokoroModel}" \
        --set-default SPEECH_KOKORO_VOICES "${kokoroVoices}" \
        --set-default SPEECH_TTS_WORKER_BIN "$out/bin/speech-tts-worker" \
        --set-default SPEECH_FFMPEG_BIN "${ffmpeg-headless}/bin/ffmpeg"

      ln -s "${cli}/bin/speech" "$out/bin/speech"
      runHook postInstall
    '';

  passthru = {
    inherit
      cli
      whisperModel
      kokoroModel
      kokoroVoices
      ;

    tests.unit =
      runCommand "speech-tests" { nativeBuildInputs = [ testPython ]; } # sh
        ''
          cp -r ${./speech_service} speech_service
          cp -r ${./tests} tests
          PYTHONPATH=. python3 -m unittest discover -s tests -v
          touch "$out"
        '';
  };

  meta = {
    description = "RAM-efficient queued STT (whisper.cpp) and TTS (Kokoro-82M ONNX) service";
    mainProgram = "speech-server";
  };
}
