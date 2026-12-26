{
  lib,
  callPackage,
  config,
  python3,
  python3Packages,
  fetchFromGitHub,
  makeWrapper,
  nix-update-script,
  runCommand,
  versionCheckHook,
  writableTmpDirAsHomeHook,

  rocmSupport ? config.rocmSupport,
  rocmGpuTargets ? null,

  cudaSupport ? config.cudaSupport,
  cudaArches ? null,

  syclSupport ? false,
  syclAotTargets ? [ ],

  extraEngines ? [ ],
}:

let
  shapeNames = [
    "q4_lite"
    "hy4"
    "inkling2"
    "dsv41"
    "ling32"
    "nemochonk"
    "glimmer"
  ];

  mkBackendEngines =
    {
      version,
      src,
      backend,
    }:
    let
      mk =
        shape:
        callPackage ./engine.nix {
          inherit
            version
            src
            backend
            shape
            ;
        };
    in
    {
      main = mk null;
    }
    // lib.genAttrs shapeNames mk;

  mkComponentsRoot =
    {
      version,
      engines,
    }:
    runCommand "strata-system-components-${version}" { } ''
      mkdir -p "$out"
      ${lib.concatMapStringsSep "\n" (eng: ''
        for pkg in "${eng}"/share/strata/components/engine/*; do
          if [ -d "$pkg" ]; then
            mkdir -p "$out/engine"
            ln -s "$pkg" "$out/engine/$(basename "$pkg")"
          fi
        done
        for shapeDir in "${eng}"/share/strata/components/shapes/*; do
          if [ -d "$shapeDir/engine" ]; then
            shapeName=$(basename "$shapeDir")
            for pkg in "$shapeDir"/engine/*; do
              if [ -d "$pkg" ]; then
                mkdir -p "$out/shapes/$shapeName/engine"
                ln -s "$pkg" "$out/shapes/$shapeName/engine/$(basename "$pkg")"
              fi
            done
          fi
        done
      '') engines}
    '';

  mkWithEngines =
    baseCli: engineSelector:
    let
      selected =
        if builtins.isFunction engineSelector then
          engineSelector baseCli.engines
        else
          engineSelector;
      componentsRoot = mkComponentsRoot {
        inherit (baseCli) version;
        engines = selected;
      };
    in
    runCommand "${baseCli.pname}-with-engines-${baseCli.version}"
      {
        nativeBuildInputs = [ makeWrapper ];
        passthru = baseCli.passthru // {
          unwrapped = baseCli;
          attachedEngines = selected;
          inherit componentsRoot;
          withEngines = more: mkWithEngines baseCli (selected ++ (if builtins.isFunction more then more baseCli.engines else more));
        };
        meta = baseCli.meta // {
          license =
            if lib.any (e: (e.meta.license or null) == lib.licenses.unfree) selected then
              lib.licenses.unfree
            else
              baseCli.meta.license;
        };
      }
      ''
        mkdir -p "$out/bin"
        ln -s "${baseCli}/share" "$out/share"
        makeWrapper "${baseCli}/bin/strata" "$out/bin/strata" \
          --prefix STRATA_SYSTEM_COMPONENTS_DIR : "${componentsRoot}" \
          --set-default STRATA_NO_AUTO_UPDATE 1
      '';
in
python3Packages.buildPythonApplication (finalAttrs:
  let
    engines = {
      rocm = mkBackendEngines {
        inherit (finalAttrs) version src;
        backend = "hip";
      };
      cuda = mkBackendEngines {
        inherit (finalAttrs) version src;
        backend = "cuda";
      };
      sycl = mkBackendEngines {
        inherit (finalAttrs) version src;
        backend = "sycl";
      };
    };

    attachedEngines =
      lib.optional rocmSupport (
        engines.rocm.main.override (lib.optionalAttrs (rocmGpuTargets != null) { inherit rocmGpuTargets; })
      )
      ++ lib.optional cudaSupport (
        engines.cuda.main.override (lib.optionalAttrs (cudaArches != null) { inherit cudaArches; })
      )
      ++ lib.optional syclSupport (
        engines.sycl.main.override { inherit syclAotTargets; }
      )
      ++ extraEngines;

    defaultComponentsRoot = mkComponentsRoot {
      inherit (finalAttrs) version;
      engines = attachedEngines;
    };
  in
  {
    pname = "strata-cli";
    version = "0.2.44";
    pyproject = false;

    src = fetchFromGitHub {
      owner = "Niko1221";
      repo = "Strata";
      tag = "v${finalAttrs.version}";
      hash = "sha256-pVgvqfF5INo0LFcosOcFzNHYH1freP95zX2vzYpogic=";
    };

    patches = [
      ./system-components-dir.patch
    ];

    dependencies = with python3Packages; [
      jinja2
      numpy
      pillow
      psutil
      pyyaml
      regex
      requests
      textual
      tqdm
      truststore
      zstandard
    ];

    nativeBuildInputs = [ makeWrapper ];

    dontConfigure = true;
    dontBuild = true;
    dontWrapPythonPrograms = true;

    installPhase = ''
      runHook preInstall

      app="$out/${python3Packages.python.sitePackages}"
      mkdir -p "$app"/{bench/prompts,docs,metal,third_party}

      cp -r terminal/{strata.py,setup.py,strata_cli,strata_control,serve,data,ref,tools} "$app/"
      install -Dm644 -t "$app" terminal/requirements.txt terminal/requirements-monitor.txt
      cp -r terminal/bench/prompts/standard-v1 "$app/bench/prompts/"
      cp docs/{MANAGEMENT_PROTOCOL.md,TERMINAL_LAUNCH.md} "$app/docs/"
      cp -r engine/metal/tools "$app/metal/"
      cp -r engine/third_party/strata-gguf-py "$app/third_party/"
      install -Dm644 LICENSE "$out/share/doc/strata-cli/LICENSE"

      sed -n 's/^project(strata VERSION \([0-9.]*\).*/\1/p' engine/CMakeLists.txt > "$app/VERSION"
      test -s "$app/VERSION"

      makeWrapper ${
        python3Packages.python.withPackages (_: finalAttrs.passthru.dependencies)
      }/bin/python3 "$out/bin/strata" \
        --add-flags "$app/strata.py" \
        --set PYTHONNOUSERSITE 1 \
        --set STRATA_NO_HANDOVER 1${
          lib.optionalString (attachedEngines != [ ]) ''
            \
                    --prefix STRATA_SYSTEM_COMPONENTS_DIR : "${defaultComponentsRoot}" \
                    --set-default STRATA_NO_AUTO_UPDATE 1''
        }

      runHook postInstall
    '';

    nativeCheckInputs = [
      python3Packages.pytest-xdist
      python3Packages.pytestCheckHook
      versionCheckHook
      writableTmpDirAsHomeHook
    ];

    enabledTestPaths = [
      "terminal/tests/terminal/test_runtime.py"
      "terminal/tests/terminal/test_system_components_dir.py"
      "terminal/tests/terminal/test_tuiqa_version.py"
    ];

    pythonImportsCheck = [
      "strata_cli"
      "strata_cli.cli"
      "strata_cli.launch.app"
      "strata_control"
      "serve.server"
    ];

    passthru = {
      inherit engines attachedEngines;
      withEngines = mkWithEngines finalAttrs.finalPackage;
      updateScript = nix-update-script { };

      tests.system-components =
        let
          fakeMain = runCommand "strata-fake-engine-main" { nativeBuildInputs = [ python3 ]; } ''
            stage="$TMPDIR/stage"
            mkdir -p "$stage"
            cat > "$stage/strata" <<'EOF'
            #!/bin/sh
            echo "strata 0.1.96"
            EOF
            chmod 755 "$stage/strata"
            python3 ${./package-nix-engine.py} \
              --repo "${finalAttrs.src}" \
              --stage "$stage" \
              --out "$out/share/strata/components/engine" \
              --backend hip \
              --platform linux-x86_64 \
              --arch gfx1201 \
              --build-id "nixpkgs-test-main"
          '';
          fakeQ4Lite = runCommand "strata-fake-engine-q4-lite" { nativeBuildInputs = [ python3 ]; } ''
            stage="$TMPDIR/stage"
            mkdir -p "$stage"
            cat > "$stage/strata" <<'EOF'
            #!/bin/sh
            if [ "$1" = "--geometry" ]; then
              echo "q4_lite"
            else
              echo "strata 0.1.96"
            fi
            EOF
            chmod 755 "$stage/strata"
            python3 ${./package-nix-engine.py} \
              --repo "${finalAttrs.src}" \
              --stage "$stage" \
              --out "$out/share/strata/components/shapes/q4_lite/engine" \
              --backend hip \
              --platform linux-x86_64 \
              --arch gfx1201 \
              --shape q4_lite \
              --min-runtime 0.1.84 \
              --build-id "nixpkgs-test-q4-lite"
          '';
          wrapped = finalAttrs.finalPackage.withEngines [
            fakeMain
            fakeQ4Lite
          ];
        in
        runCommand "strata-cli-test-system-components"
          {
            nativeBuildInputs = [
              python3
              wrapped
            ];
          }
          ''
            export HOME="$TMPDIR/home"
            export STRATA_COMPONENTS_DIR="$TMPDIR/user-components"
            export STRATA_ENGINE_BACKEND="hip"
            mkdir -p "$HOME" "$STRATA_COMPONENTS_DIR"

            strata components engine --full --output json > "$TMPDIR/report.json"
            python3 - "$TMPDIR/report.json" <<'PY'
            import json, sys
            rep = json.loads(open(sys.argv[1], encoding="utf-8").read())
            assert rep["usable"] is True, rep
            assert rep["problems"] == [], rep
            assert rep["engine"]["id"] == "strata-engine", rep
            shapes = {row["shape"]: row for row in rep.get("shapes") or []}
            assert "q4_lite" in shapes and shapes["q4_lite"]["usable"] is True, rep
            PY
            touch "$out"
          '';
    };

    meta = {
      description = "Terminal client for running local AI models with Strata";
      homepage = "https://github.com/Niko1221/Strata";
      changelog = "https://github.com/Niko1221/Strata/releases/tag/${finalAttrs.src.tag}";
      license =
        if syclSupport || lib.any (e: (e.meta.license or null) == lib.licenses.unfree) attachedEngines then
          lib.licenses.unfree
        else
          lib.licenses.mit;
      maintainers = with lib.maintainers; [ liberodark ];
      mainProgram = "strata";
      platforms = lib.platforms.linux;
    };
  }
)
