{
  lib,
  stdenv,
  cmake,
  ninja,
  python3,
  autoAddDriverRunpath,
  rocmPackages,
  cudaPackages,
  intel-oneapi-toolkit,
  level-zero,

  version,
  src,
  backend, # "hip" | "cuda" | "sycl"
  shape ? null, # null (main) | "q4_lite" | "hy4" | "inkling2" | "dsv41" | "ling32" | "nemochonk" | "glimmer"

  # ROCm options
  rocmGpuTargets ? null,
  hipblasltSupport ? true,

  # CUDA options.
  # Note from Strata/tools/nix/flake.nix: CUDA 13.0 is known-good for sm_120 while
  # 13.2.0/13.2.1 miscompiled sm_120. Callers can pass `cudaPackages = pkgs.cudaPackages_13_0`
  # (or `cudaPackages_12` for Pascal/Volta sm_60/sm_61/sm_70) via `.override`.
  cudaArches ? null,

  # Intel SYCL options: empty list builds universal SPIR-V JIT, or e.g. [ "bmg-g21" "bmg-g31" ] for AOT.
  syclAotTargets ? [ ],

  # Vision readers (built for main engine and q4_lite on HIP/CUDA, and CPU reader for q4_lite on SYCL).
  withVision ? (shape == null || shape == "q4_lite"),
}:

let
  inherit (lib)
    concatMapStringsSep
    concatStringsSep
    escapeShellArg
    escapeShellArgs
    optional
    optionalString
    optionals
    ;

  isHip = backend == "hip";
  isCuda = backend == "cuda";
  isSycl = backend == "sycl";

  validShapes = [
    null
    "q4_lite"
    "hy4"
    "inkling2"
    "dsv41"
    "ling32"
    "nemochonk"
    "glimmer"
  ];

  # Wave32 RDNA architectures accepted by engine/cmake/hip_backend.cmake.
  # Filtering nixpkgs' default rocmPackages.clr.gpuTargets avoids passing wave64
  # CDNA/Vega targets (gfx900/gfx906/gfx908/gfx90a/gfx942/gfx950) that cause a CMake error.
  supportedRocmTargets = [
    "gfx1010"
    "gfx1011"
    "gfx1012"
    "gfx1030"
    "gfx1031"
    "gfx1032"
    "gfx1034"
    "gfx1100"
    "gfx1101"
    "gfx1102"
    "gfx1103"
    "gfx1150"
    "gfx1151"
    "gfx1152"
    "gfx1153"
    "gfx1170"
    "gfx1171"
    "gfx1172"
    "gfx1200"
    "gfx1201"
    "gfx1250"
  ];

  effectiveRocmGpuTargets =
    if rocmGpuTargets != null then
      rocmGpuTargets
    else
      rocmPackages.clr.localGpuTargets
        or (lib.intersectLists supportedRocmTargets rocmPackages.clr.gpuTargets);

  rocmArchsStr = concatStringsSep ";" effectiveRocmGpuTargets;

  cudaMajor = cudaPackages.cudaMajorVersion;
  cudaMajorMinor = cudaPackages.cudaMajorMinorVersion;
  cudaVariant = "cuda${cudaMajor}";
  cudaMinDriver = if cudaMajor == "12" then "575.51" else "580.65";

  normalizeCudaArch =
    arch:
    let
      s = lib.removePrefix "compute_" (lib.removePrefix "sm_" (lib.replaceStrings [ "." ] [ "" ] (toString arch)));
    in
    lib.removeSuffix "a" (lib.removeSuffix "f" s);

  rawCudaArches =
    if cudaArches != null then
      map normalizeCudaArch cudaArches
    else
      map normalizeCudaArch cudaPackages.flags.cudaCapabilities;

  minCudaArch = if cudaMajor == "12" then 60 else 75;
  effectiveCudaArches = builtins.filter (a: lib.toInt a >= minCudaArch) rawCudaArches;
  cudaLastArch = lib.last effectiveCudaArches;
  cudaSm60 = cudaMajor == "12" && lib.any (a: lib.toInt a < 75) effectiveCudaArches;

  # Main engine, q4_lite, ling32, and vision pass "<arch>-real;...;<last>-virtual"
  # (matching tools/packaging/build_cuda_linux.sh).
  cudaArchsRealVirtual = concatStringsSep ";" (
    map (a: "${a}-real") effectiveCudaArches ++ [ "${cudaLastArch}-virtual" ]
  );
  # Standalone custom shapes (dsv41, nemochonk, glimmer) use plain arches with `a` suffix for sm_120/121.
  cudaArchsStandalone = concatStringsSep ";" (
    map (a: if a == "120" || a == "121" then "${a}a" else a) effectiveCudaArches
  );
  cudaManifestArches =
    map (a: "sm_${a}") effectiveCudaArches ++ [ "compute_${cudaLastArch}" ];
  cudaVisionArches = concatStringsSep ";" effectiveCudaArches;

  syclAotStr = concatStringsSep "," syclAotTargets;
  syclIntelGpuTargets =
    if syclAotTargets == [ ] then
      "spir64"
    else
      concatStringsSep "," (
        [ "spir64" ] ++ map (t: "intel_gpu_${lib.replaceStrings [ "-" ] [ "_" ] t}") syclAotTargets
      );
  syclManifestArches =
    if syclAotTargets == [ ] then
      [ "intel-arc" ]
    else
      [ "intel-arc" ] ++ syclAotTargets;

  manifestArches =
    if isHip then
      effectiveRocmGpuTargets
    else if isCuda then
      cudaManifestArches
    else
      syclManifestArches;

  effectiveStdenv =
    if isHip then
      rocmPackages.rocmClangStdenv
    else if isCuda then
      cudaPackages.backendStdenv
    else if isSycl then
      intel-oneapi-toolkit.stdenv
    else
      throw "strata-engine: unsupported backend ${backend}";

  strataPlatform =
    if effectiveStdenv.hostPlatform.isx86_64 then
      "linux-x86_64"
    else if effectiveStdenv.hostPlatform.isAarch64 then
      "linux-aarch64"
    else
      throw "strata-engine: unsupported host platform ${effectiveStdenv.hostPlatform.system}";

  shapeMeta = {
    main = {
      componentSubdir = "engine";
      entrypoint = "strata";
      minRuntime = "";
      features = [ ];
      label = "main";
    };
    q4_lite = {
      componentSubdir = "shapes/q4_lite/engine";
      entrypoint = "strata";
      minRuntime = "0.1.84";
      features = [ ];
      label = "q4-lite";
    };
    hy4 = {
      componentSubdir = "shapes/hy4/engine";
      entrypoint = "strata-hy4";
      minRuntime = "";
      features = [ ];
      label = "hy4";
    };
    inkling2 = {
      componentSubdir = "shapes/inkling2/engine";
      entrypoint = "strata-inkling";
      minRuntime = "";
      features = [ ];
      label = "inkling2";
    };
    dsv41 = {
      componentSubdir = "shapes/dsv41/engine";
      entrypoint = "strata-dsv41";
      minRuntime = "";
      features = [ ];
      label = "dsv41";
    };
    ling32 = {
      componentSubdir = "shapes/ling32/engine";
      entrypoint = "strata-ling32";
      minRuntime = "";
      features = [ ];
      label = "ling32";
    };
    nemochonk = {
      componentSubdir = "shapes/nemochonk/engine";
      entrypoint = "strata-nemochonk";
      minRuntime = "";
      features = [ ];
      label = "nemochonk";
    };
    glimmer = {
      componentSubdir = "shapes/glimmer/engine";
      entrypoint = "strata-glimmer";
      minRuntime = "";
      features = [ ];
      label = "glimmer";
    };
  };

  shapeKey = if shape == null then "main" else shape;
  info = shapeMeta.${shapeKey};

  variant = if isCuda then cudaVariant else "";

  buildIdSuffix =
    if isHip then
      "rocm"
    else if isCuda then
      "${cudaVariant}-${cudaMajorMinor}"
    else
      "oneapi${intel-oneapi-toolkit.version}";

  buildId = "nixpkgs-${version}-${buildIdSuffix}";

  hipCmakeFlags = [
    "-DCMAKE_HIP_COMPILER=${rocmPackages.clr.hipClangPath}/clang++"
    "-DCMAKE_HIP_COMPILER_ROCM_ROOT=${rocmPackages.clr}"
    "-DCMAKE_HIP_ARCHITECTURES=${rocmArchsStr}"
  ];

  sharedEngineCmakeFlags = [
    "-DCMAKE_BUILD_TYPE=Release"
    "-DSTRATA_BUILD_TESTS=OFF"
    "-DSTRATA_NATIVE_EXPERTS=ON"
    "-DSTRATA_PORTABLE=ON"
    "-DSTRATA_Q6K_EXPERTS=ON"
    "-DFETCHCONTENT_FULLY_DISCONNECTED=ON"
  ];

  # Per-(shape, backend) CMake source directory, flags, build target, and built executable relative path.
  buildSpec =
    if shape == null || shape == "q4_lite" then
      let
        geomFlag = optional (shape == "q4_lite") "-DSTRATA_GEOMETRY=q4_lite";
      in
      if isHip then
        {
          sourceDir = "engine";
          target = "strata";
          builtExe = "build-engine/strata";
          cmakeFlags =
            sharedEngineCmakeFlags
            ++ hipCmakeFlags
            ++ geomFlag
            ++ [
              "-DSTRATA_ENABLE_HIP=ON"
              "-DSTRATA_ENABLE_CUDA=OFF"
              "-DSTRATA_ENABLE_SYCL=OFF"
            ];
        }
      else if isCuda then
        {
          sourceDir = "engine";
          target = "strata";
          builtExe = "build-engine/strata";
          cmakeFlags =
            sharedEngineCmakeFlags
            ++ geomFlag
            ++ [
              "-DSTRATA_ENABLE_CUDA=ON"
              "-DSTRATA_ENABLE_HIP=OFF"
              "-DSTRATA_ENABLE_SYCL=OFF"
              "-DSTRATA_EXPERIMENTAL_SM60=${if cudaSm60 then "ON" else "OFF"}"
              "-DCMAKE_CUDA_ARCHITECTURES=${cudaArchsRealVirtual}"
            ];
        }
      else
        {
          sourceDir = "engine/sycl";
          target = "strata";
          builtExe = "build-engine/strata";
          cmakeFlags = [
            "-DCMAKE_BUILD_TYPE=Release"
            "-DCMAKE_C_COMPILER=icx"
            "-DCMAKE_CXX_COMPILER=icpx"
            "-DSTRATA_SYCL_PARITY=OFF"
            "-DSTRATA_SYCL_IQ_DECODE_FAST=ON"
            "-DFETCHCONTENT_FULLY_DISCONNECTED=ON"
          ]
          ++ geomFlag
          ++ optional (syclAotStr != "") "-DSTRATA_SYCL_AOT=${syclAotStr}";
        }
    else if shape == "hy4" then
      if isHip then
        {
          sourceDir = "engine";
          target = "strata-hy4";
          builtExe = "build-engine/strata-hy4";
          cmakeFlags =
            sharedEngineCmakeFlags
            ++ hipCmakeFlags
            ++ [
              "-DSTRATA_ENABLE_HIP=ON"
              "-DSTRATA_ENABLE_CUDA=OFF"
              "-DSTRATA_ENABLE_SYCL=OFF"
              "-DSTRATA_BUILD_HY4=ON"
            ];
        }
      else if isCuda then
        {
          sourceDir = "engine";
          target = "strata-hy4";
          builtExe = "build-engine/strata-hy4";
          cmakeFlags =
            sharedEngineCmakeFlags
            ++ [
              "-DSTRATA_ENABLE_CUDA=ON"
              "-DSTRATA_ENABLE_HIP=OFF"
              "-DSTRATA_ENABLE_SYCL=OFF"
              "-DSTRATA_BUILD_HY4=ON"
              "-DSTRATA_EXPERIMENTAL_SM60=${if cudaSm60 then "ON" else "OFF"}"
              "-DCMAKE_CUDA_ARCHITECTURES=${cudaArchsRealVirtual}"
            ];
        }
      else
        {
          sourceDir = "engine/src/hy4flash/sycl";
          target = "strata-hy4-sycl";
          builtExe = "build-engine/strata-hy4-sycl";
          cmakeFlags = [
            "-DCMAKE_BUILD_TYPE=Release"
            "-DCMAKE_C_COMPILER=icx"
            "-DCMAKE_CXX_COMPILER=icpx"
            "-DSTRATA_BUILD_TESTS=OFF"
            "-DSTRATA_SYCL_AOT=${if syclAotStr != "" then "${syclAotStr},spir64" else ""}"
          ];
        }
    else if shape == "inkling2" then
      if isHip then
        {
          sourceDir = "engine";
          target = "strata-inkling";
          builtExe = "build-engine/src/inkling2/strata-inkling";
          cmakeFlags =
            sharedEngineCmakeFlags
            ++ hipCmakeFlags
            ++ [
              "-DSTRATA_ENABLE_HIP=ON"
              "-DSTRATA_ENABLE_CUDA=OFF"
              "-DSTRATA_ENABLE_SYCL=OFF"
              "-DSTRATA_BUILD_INKLING2=ON"
              "-DSTRATA_HIP_ARCHS=${rocmArchsStr}"
            ];
        }
      else if isCuda then
        {
          sourceDir = "engine";
          target = "strata-inkling";
          builtExe = "build-engine/src/inkling2/strata-inkling";
          cmakeFlags =
            sharedEngineCmakeFlags
            ++ [
              "-DSTRATA_ENABLE_CUDA=ON"
              "-DSTRATA_ENABLE_HIP=OFF"
              "-DSTRATA_ENABLE_SYCL=OFF"
              "-DSTRATA_BUILD_INKLING2=ON"
              "-DSTRATA_EXPERIMENTAL_SM60=${if cudaSm60 then "ON" else "OFF"}"
              "-DCMAKE_CUDA_ARCHITECTURES=${cudaArchsRealVirtual}"
              "-DSTRATA_INK_CUDA_ARCHS=${cudaArchsRealVirtual}"
            ];
        }
      else
        {
          sourceDir = "engine/src/inkling2";
          target = "strata-inkling";
          builtExe = "build-engine/strata-inkling";
          cmakeFlags = [
            "-DCMAKE_BUILD_TYPE=Release"
            "-DCMAKE_C_COMPILER=icx"
            "-DCMAKE_CXX_COMPILER=icpx"
            "-DSTRATA_BUILD_TESTS=OFF"
            "-DSTRATA_ENABLE_SYCL=ON"
            "-DSTRATA_SYCL_TARGETS=${syclIntelGpuTargets}"
          ];
        }
    else if shape == "dsv41" then
      if isHip then
        {
          sourceDir = "engine/src/dsv41";
          target = "strata-dsv41";
          builtExe = "build-engine/strata-dsv41";
          cmakeFlags = [
            "-DCMAKE_BUILD_TYPE=Release"
            "-DSTRATA_ENABLE_HIP=ON"
            "-DSTRATA_ENABLE_CUDA=OFF"
            "-DSTRATA_BUILD_TESTS=OFF"
            "-DSTRATA_BUILD_ID=${buildId}"
          ]
          ++ hipCmakeFlags;
        }
      else if isCuda then
        {
          sourceDir = "engine/src/dsv41";
          target = "strata-dsv41";
          builtExe = "build-engine/strata-dsv41";
          cmakeFlags = [
            "-DCMAKE_BUILD_TYPE=Release"
            "-DSTRATA_ENABLE_CUDA=ON"
            "-DSTRATA_ENABLE_HIP=OFF"
            "-DSTRATA_BUILD_TESTS=OFF"
            "-DSTRATA_BUILD_ID=${buildId}"
            "-DCMAKE_CUDA_ARCHITECTURES=${cudaArchsStandalone}"
          ];
        }
      else
        {
          sourceDir = "engine/src/dsv41/sycl";
          target = "strata-dsv41";
          builtExe = "build-engine/strata-dsv41";
          cmakeFlags = [
            "-DCMAKE_BUILD_TYPE=Release"
            "-DCMAKE_C_COMPILER=icx"
            "-DCMAKE_CXX_COMPILER=icpx"
            "-DSTRATA_BUILD_TESTS=OFF"
            "-DSTRATA_BUILD_ID=${buildId}"
            "-DSTRATA_SYCL_AOT=${if syclAotStr != "" then "spir64,${syclAotStr}" else ""}"
          ];
        }
    else if shape == "ling32" then
      if isHip then
        {
          sourceDir = "engine/src/ling32";
          target = "strata-ling32";
          builtExe = "build-engine/strata-ling32";
          cmakeFlags = [
            "-DCMAKE_BUILD_TYPE=Release"
            "-DLING32_HIP=ON"
            "-DLING32_VENDORED_ZSTD=ON"
            "-DLING32_HIP_ARCH=${rocmArchsStr}"
          ]
          ++ hipCmakeFlags;
        }
      else if isCuda then
        {
          sourceDir = "engine/src/ling32";
          target = "strata-ling32";
          builtExe = "build-engine/strata-ling32";
          cmakeFlags = [
            "-DCMAKE_BUILD_TYPE=Release"
            "-DLING32_CUDA=ON"
            "-DLING32_VENDORED_ZSTD=ON"
            "-DLING32_CUDA_ARCH=${cudaArchsRealVirtual}"
          ];
        }
      else
        {
          sourceDir = "engine/src/ling32";
          target = "strata-ling32";
          builtExe = "build-engine/strata-ling32";
          cmakeFlags = [
            "-DCMAKE_BUILD_TYPE=Release"
            "-DCMAKE_C_COMPILER=icx"
            "-DCMAKE_CXX_COMPILER=icpx"
            "-DLING32_SYCL=ON"
            "-DLING32_VENDORED_ZSTD=ON"
            "-DLING32_SYCL_TARGETS=${syclIntelGpuTargets}"
          ];
        }
    else if shape == "nemochonk" then
      if isHip then
        {
          sourceDir = "engine/src/nemochonk/hip";
          target = "ncx";
          builtExe = "build-engine/ncx";
          cmakeFlags = [
            "-DCMAKE_BUILD_TYPE=Release"
            "-DNC_HIP_ARCH=${rocmArchsStr}"
          ]
          ++ hipCmakeFlags;
        }
      else if isCuda then
        {
          sourceDir = "engine/src/nemochonk";
          target = "ncx";
          builtExe = "build-engine/ncx";
          cmakeFlags = [
            "-DCMAKE_BUILD_TYPE=Release"
            "-DNCX_FLEET_RPATH=OFF"
            "-DCMAKE_CUDA_ARCHITECTURES=${cudaArchsStandalone}"
          ];
        }
      else
        {
          sourceDir = "engine/src/nemochonk/sycl/ncsy";
          target = "ncsy";
          builtExe = "build-engine/strata-nemochonk";
          cmakeFlags = [
            "-DCMAKE_BUILD_TYPE=Release"
            "-DCMAKE_C_COMPILER=icx"
            "-DCMAKE_CXX_COMPILER=icpx"
            "-DNCSY_WITH_PACK_KERNELS=OFF"
            "-DNCSY_TARGETS=${syclIntelGpuTargets}"
          ];
        }
    else if shape == "glimmer" then
      if isHip then
        {
          sourceDir = "engine/src/glimmer";
          target = "strata-glimmer";
          builtExe = "build-engine/strata-glimmer";
          cmakeFlags = [
            "-DCMAKE_BUILD_TYPE=Release"
            "-DSTRATA_ENABLE_HIP=ON"
            "-DSTRATA_BUILD_TESTS=OFF"
          ]
          ++ hipCmakeFlags;
        }
      else if isCuda then
        {
          sourceDir = "engine/src/glimmer";
          target = "strata-glimmer";
          builtExe = "build-engine/strata-glimmer";
          cmakeFlags = [
            "-DCMAKE_BUILD_TYPE=Release"
            "-DSTRATA_BUILD_TESTS=OFF"
            "-DCMAKE_CUDA_ARCHITECTURES=${cudaArchsStandalone}"
          ];
        }
      else
        {
          sourceDir = "engine/src/glimmer";
          target = "strata-glimmer";
          builtExe = "build-engine/strata-glimmer";
          cmakeFlags = [
            "-DCMAKE_BUILD_TYPE=Release"
            "-DCMAKE_C_COMPILER=icx"
            "-DCMAKE_CXX_COMPILER=icpx"
            "-DSTRATA_ENABLE_SYCL=ON"
            "-DSTRATA_BUILD_TESTS=OFF"
            "-DSTRATA_SYCL_AOT=${if syclAotStr != "" then "spir64,${syclAotStr}" else ""}"
          ];
        }
    else
      throw "strata-engine: unhandled shape ${toString shape}";

  buildCpuVision = withVision && (shape == null || shape == "q4_lite") && (isHip || (isSycl && shape == "q4_lite"));
  buildHipVision = withVision && (shape == null || shape == "q4_lite") && isHip;
  buildCudaVision = withVision && (shape == null || shape == "q4_lite") && isCuda;

  rocmBuildInputs =
    with rocmPackages;
    [
      clr
      hipblas
      rocblas
    ]
    ++ optionals hipblasltSupport [ hipblaslt ];

  cudaBuildInputs =
    with cudaPackages;
    [
      cuda_cudart
      libcublas
      (cudaPackages.cccl or cudaPackages.cuda_cccl)
    ];

  syclBuildInputs = [
    intel-oneapi-toolkit
    level-zero
  ];

  packagerArgs =
    [
      "--backend"
      backend
      "--platform"
      strataPlatform
      "--entrypoint"
      info.entrypoint
      "--build-id"
      buildId
      "--notes"
      "Built from source in nixpkgs (${backend}${optionalString (shape != null) ", shape=${shape}"})"
    ]
    ++ (if isSycl then [ "--no-portable" ] else [ "--portable" ])
    ++ lib.concatMap (a: [ "--arch" a ]) manifestArches
    ++ optionals (variant != "") [
      "--variant"
      variant
    ]
    ++ optionals (shape != null) [
      "--shape"
      shape
    ]
    ++ optionals (info.minRuntime != "") [
      "--min-runtime"
      info.minRuntime
    ]
    ++ lib.concatMap (f: [ "--feature" f ]) info.features
    ++ optionals isCuda [
      "--min-driver"
      "nvidia=${cudaMinDriver}"
      "--cuda-version"
      cudaMajorMinor
    ]
    ++ optionals buildCudaVision [
      "--vision-archs"
      cudaVisionArches
    ]
    ++ optionals (isHip && hipblasltSupport && (shape == null || shape == "q4_lite")) [
      "--rocm-hipblaslt"
      "${rocmPackages.hipblaslt}"
    ]
    ++ optionals isSycl [
      "--sycl-info"
      "oneAPI DPC++ ${intel-oneapi-toolkit.version} (${if syclAotStr != "" then "AOT ${syclAotStr}" else "JIT from SPIR-V"})"
    ];

in
assert lib.assertOneOf "backend" backend [
  "hip"
  "cuda"
  "sycl"
];
assert lib.assertOneOf "shape" shape validShapes;
assert lib.assertMsg (!isHip || effectiveRocmGpuTargets != [ ])
  "strata-engine (hip): rocmGpuTargets must not be empty";
assert lib.assertMsg (!isCuda || effectiveCudaArches != [ ])
  "strata-engine (cuda): cudaArches must contain at least one architecture >= sm_${toString minCudaArch}";

effectiveStdenv.mkDerivation (finalAttrs: {
  pname = "strata-engine-${info.label}-${backend}";
  inherit version src;

  nativeBuildInputs = [
    cmake
    ninja
    python3
  ]
  ++ optionals isCuda [
    autoAddDriverRunpath
    cudaPackages.cuda_nvcc
  ];

  buildInputs =
    optionals isHip rocmBuildInputs
    ++ optionals isCuda cudaBuildInputs
    ++ optionals isSycl syclBuildInputs;

  # Fortify adds __memcpy_chk references to SYCL device code, which the GPU driver
  # cannot resolve at runtime (same as llama-cpp).
  hardeningDisable = optionals isSycl [
    "fortify"
    "fortify3"
  ];

  dontUseCmakeConfigure = true;

  configurePhase = ''
    runHook preConfigure

    if [ ! -e .git ] && [ ! -f BUILD_ID ]; then
      printf '%s\n' ${escapeShellArg (builtins.substring 0 9 "v${version}")} > BUILD_ID
    fi

    ${optionalString isHip ''
      export HIP_PLATFORM=amd
      export HIP_COMPILER=clang
      export HIP_RUNTIME=rocclr
      export ROCM_PATH="${rocmPackages.clr}"
      export HIP_PATH="${rocmPackages.clr}"
    ''}

    engineVersion=$(sed -n 's/^[[:space:]]*project([^)]*VERSION[[:space:]]*\([0-9][0-9.]*\).*/\1/p' engine/CMakeLists.txt | head -n 1)
    test -n "$engineVersion"

    extraVersionFlags=()
    ${optionalString (shape == "nemochonk" && isSycl) ''
      extraVersionFlags+=("-DNCSY_VERSION=$engineVersion")
    ''}
    ${optionalString (shape == "glimmer") ''
      extraVersionFlags+=("-DGLIMMER_VERSION=$engineVersion")
    ''}

    cmake -G Ninja -S ${escapeShellArg buildSpec.sourceDir} -B build-engine \
      ${escapeShellArgs buildSpec.cmakeFlags} \
      "''${extraVersionFlags[@]}"

    ${optionalString buildCpuVision ''
      cmake -G Ninja -S terminal/tools/vision -B build-vision-cpu \
        -DCMAKE_BUILD_TYPE=Release \
        -DSTRATA_VISION_CUDA=OFF \
        -DSTRATA_PORTABLE=ON
    ''}

    ${optionalString buildHipVision ''
      cmake -G Ninja -S terminal/tools/vision -B build-vision-hip \
        -DCMAKE_BUILD_TYPE=Release \
        -DSTRATA_VISION_HIP=ON \
        -DSTRATA_VISION_HIP_ARCHS=${escapeShellArg rocmArchsStr} \
        -DSTRATA_PORTABLE=ON \
        ${escapeShellArgs hipCmakeFlags}
    ''}

    ${optionalString buildCudaVision ''
      cmake -G Ninja -S terminal/tools/vision -B build-vision-cuda \
        -DCMAKE_BUILD_TYPE=Release \
        -DSTRATA_VISION_CUDA=ON \
        -DSTRATA_PORTABLE=ON \
        -DCMAKE_CUDA_ARCHITECTURES=${escapeShellArg cudaArchsRealVirtual}
    ''}

    runHook postConfigure
  '';

  buildPhase = ''
    runHook preBuild

    cmake --build build-engine --target ${escapeShellArg buildSpec.target} -j "$NIX_BUILD_CORES"

    ${optionalString buildCpuVision ''
      cmake --build build-vision-cpu --target strata-vision -j "$NIX_BUILD_CORES"
    ''}
    ${optionalString buildHipVision ''
      cmake --build build-vision-hip --target strata-vision -j "$NIX_BUILD_CORES"
    ''}
    ${optionalString buildCudaVision ''
      cmake --build build-vision-cuda --target strata-vision -j "$NIX_BUILD_CORES"
    ''}

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    stage="$TMPDIR/strata-stage"
    rm -rf "$stage"
    mkdir -p "$stage"

    builtExe=${escapeShellArg buildSpec.builtExe}
    if [ ! -f "$builtExe" ]; then
      builtExe=$(find build-engine -maxdepth 3 -name ${escapeShellArg (baseNameOf buildSpec.builtExe)} -type f | head -n 1)
    fi
    test -x "$builtExe"
    install -Dm755 "$builtExe" "$stage/${info.entrypoint}"

    ${optionalString buildCpuVision ''
      install -Dm755 build-vision-cpu/bin/strata-vision "$stage/strata-vision"
    ''}
    ${optionalString buildHipVision ''
      install -Dm755 build-vision-hip/bin/strata-vision-hip "$stage/strata-vision-hip"
    ''}
    ${optionalString buildCudaVision ''
      install -Dm755 build-vision-cuda/bin/strata-vision "$stage/strata-vision"
    ''}

    compParent="$out/share/strata/components/${info.componentSubdir}"
    python3 ${./package-nix-engine.py} \
      --repo "$PWD" \
      --stage "$stage" \
      --out "$compParent" \
      ${escapeShellArgs packagerArgs}

    pkgDir=$(find "$compParent" -mindepth 1 -maxdepth 1 -type d | head -n 1)
    test -d "$pkgDir"

    mkdir -p "$out/bin"
    ln -s "$pkgDir/${info.entrypoint}" "$out/bin/${info.entrypoint}"

    # Recompute manifest hashes AFTER fixupPhase (strip, patchelf --shrink-rpath,
    # and autoAddDriverRunpath) so every file's recorded SHA-256 and byte length
    # match the final binaries on disk.
    strataSrcRoot="$PWD"
    finalizeStrataComponentManifest() {
      python3 ${./package-nix-engine.py} --repo "$strataSrcRoot" --refresh "$pkgDir"
    }
    postFixupHooks+=(finalizeStrataComponentManifest)

    runHook postInstall
  '';

  doInstallCheck = effectiveStdenv.buildPlatform.canExecute effectiveStdenv.hostPlatform;

  installCheckPhase = ''
    runHook preInstallCheck

    pkgDir=$(find "$out/share/strata/components/${info.componentSubdir}" -mindepth 1 -maxdepth 1 -type d | head -n 1)
    test -d "$pkgDir"

    python3 ${./package-nix-engine.py} --repo "$PWD" --verify "$pkgDir"

    # Verify ELF RUNPATH resolves cleanly with empty LD_LIBRARY_PATH and no GPU.
    versionLine=$(env -i "$pkgDir/${info.entrypoint}" --version | head -n 1)
    echo "engine --version: $versionLine"
    case "$versionLine" in
      strata*) ;;
      *) echo "unexpected --version output: $versionLine" >&2; exit 1 ;;
    esac

    ${optionalString (shape == "q4_lite") ''
      geomLine=$(env -i "$pkgDir/strata" --geometry | head -n 1)
      echo "engine --geometry: $geomLine"
      test "$geomLine" = "q4_lite"
    ''}

    for reader in strata-vision strata-vision-hip; do
      if [ -f "$pkgDir/$reader" ]; then
        env -i "$pkgDir/$reader" --version
      fi
    done

    runHook postInstallCheck
  '';

  passthru = {
    inherit backend shape;
    inherit (info) componentSubdir entrypoint;
  };

  meta = {
    description = "Strata ${info.label} GPU inference engine (${backend})";
    homepage = "https://github.com/Niko1221/Strata";
    license = if isSycl then lib.licenses.unfree else lib.licenses.mit;
    mainProgram = info.entrypoint;
    platforms =
      if isSycl then
        lib.intersectLists [ "x86_64-linux" ] intel-oneapi-toolkit.meta.platforms
      else if isHip then
        [ "x86_64-linux" ]
      else
        [
          "x86_64-linux"
          "aarch64-linux"
        ];
  };
})
