#!/usr/bin/env python3
"""Package a Nix-built Strata engine or shape engine into a verified engine component directory.

Unlike upstream ``tools/packaging/package_engine.py`` (which bundles third-party .so copies and
rejects non-$ORIGIN RUNPATHs), Nix-built engines link against nixpkgs ROCm/CUDA/oneAPI libraries
directly via ELF RUNPATH. This helper generates ``BUILD.json``, stages matching hipBLASLt tuning
tables when available, emits a schema-2 ``engine-component.json`` listing every regular file with
its exact SHA-256 and byte length (no symlinks inside the package folder, no ``local: true``), and
verifies the finished directory with ``strata_control.engine_component``.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import sys
from pathlib import Path


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def _engine_version(repo: Path) -> str:
    text = (repo / "engine" / "CMakeLists.txt").read_text(encoding="utf-8")
    match = re.search(r"^\s*project\s*\(\s*strata\s+VERSION\s+([0-9][0-9.]*)", text, re.M)
    if not match:
        raise SystemExit(f"cannot read engine version from {repo / 'engine' / 'CMakeLists.txt'}")
    return match.group(1)


def _collect_regular_files(stage: Path, entrypoint: str, manifest_name: str) -> list[str]:
    chosen: set[str] = set()
    for path in sorted(stage.rglob("*")):
        if path.is_symlink():
            raise SystemExit(f"refusing symlink inside component stage: {path}")
        if not path.is_file():
            continue
        rel = path.relative_to(stage).as_posix()
        if rel == manifest_name:
            continue
        chosen.add(rel)
    if entrypoint not in chosen:
        raise SystemExit(f"entrypoint {entrypoint!r} missing from stage {stage}")
    chosen.discard(entrypoint)
    return [entrypoint] + sorted(chosen)


def _refresh_manifest(repo: Path, folder: Path) -> int:
    sys.path.insert(0, str(repo / "terminal"))
    from strata_control import engine_component as ec  # noqa: E402

    manifest_path = folder / ec.MANIFEST
    data = json.loads(manifest_path.read_text(encoding="utf-8-sig"))
    entrypoint = data["entrypoint"]
    chosen = _collect_regular_files(folder, entrypoint, ec.MANIFEST)
    files = []
    for rel in chosen:
        path = folder / rel
        files.append({"path": rel, "sha256": _sha256(path), "bytes": path.stat().st_size})
    data["files"] = files
    manifest_path.write_text(json.dumps(data, indent=1) + "\n", encoding="utf-8")
    component = ec.read_manifest_any(folder)
    ec.verify(component, full=True)
    print(f"verified {folder} ({len(files)} files, id={component.id})")
    return 0


def _verify_only(repo: Path, folder: Path) -> int:
    sys.path.insert(0, str(repo / "terminal"))
    from strata_control import engine_component as ec  # noqa: E402

    component = ec.read_manifest_any(folder)
    ec.verify(component, full=True)
    print(f"verified {folder} ({len(component.files)} files, id={component.id})")
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--repo", required=True, type=Path, help="Strata source tree root")
    ap.add_argument("--refresh", type=Path, default=None, help="Recompute SHA-256/bytes in an existing package dir after fixupPhase and verify")
    ap.add_argument("--verify", type=Path, default=None, help="Read-only full manifest and SHA-256 verification of an existing package dir")
    ap.add_argument("--stage", type=Path, help="Directory holding built binaries")
    ap.add_argument("--out", type=Path, help="Parent engine/ directory to create the package inside")
    ap.add_argument("--backend", choices=("hip", "cuda", "sycl"))
    ap.add_argument("--platform")
    ap.add_argument("--arch", dest="archs", action="append", default=[])
    ap.add_argument("--variant", default="")
    ap.add_argument("--shape", default="")
    ap.add_argument("--entrypoint", default="")
    ap.add_argument("--build-id")
    ap.add_argument("--min-driver", action="append", default=[], metavar="VENDOR=VERSION")
    ap.add_argument("--min-runtime", default="")
    ap.add_argument("--feature", dest="features", action="append", default=[])
    ap.add_argument("--portable", action=argparse.BooleanOptionalAction, default=True)
    ap.add_argument("--vision-archs", default="")
    ap.add_argument("--rocm-hipblaslt", type=Path, default=None)
    ap.add_argument("--cuda-version", default="")
    ap.add_argument("--sycl-info", default="")
    ap.add_argument("--notes", default="")
    args = ap.parse_args(argv)

    repo = args.repo.resolve()
    if args.verify is not None:
        return _verify_only(repo, args.verify.resolve())
    if args.refresh is not None:
        return _refresh_manifest(repo, args.refresh.resolve())
    for required in ("stage", "out", "backend", "platform", "build_id"):
        if not getattr(args, required):
            ap.error(f"--{required.replace('_', '-')} is required unless --refresh or --verify is given")
    sys.path.insert(0, str(repo / "terminal"))
    sys.path.insert(0, str(repo / "tools" / "packaging"))

    import kqp_fix  # noqa: E402
    import package_engine  # noqa: E402
    from strata_control import engine_component as ec, hipblaslt_tuning, shape_engine  # noqa: E402

    stage = args.stage.resolve()
    version = _engine_version(repo)
    shape = args.shape.strip()
    if shape and not shape_engine.valid(shape):
        raise SystemExit(f"invalid shape name: {shape!r}")
    if not args.archs:
        raise SystemExit(f"backend {args.backend!r} requires at least one --arch")

    entrypoint = args.entrypoint or (
        shape_engine.exe_name(shape, target=args.platform)
        if shape in shape_engine.CUSTOM_SHAPES
        else "strata"
    )
    if not (stage / entrypoint).is_file():
        raise SystemExit(f"missing entrypoint {stage / entrypoint}")

    min_driver: dict[str, str] = {}
    for item in args.min_driver:
        vendor, sep, ver = item.partition("=")
        if not sep or not vendor or not ver:
            raise SystemExit(f"invalid --min-driver {item!r} (expected VENDOR=VERSION)")
        min_driver[vendor] = ver

    build_meta: dict = {
        "version": version,
        "source": "nixpkgs",
        "backend": args.backend,
        "archs": list(args.archs),
        "portable": bool(args.portable),
    }
    if args.variant:
        build_meta["variant"] = args.variant
    if shape:
        build_meta["shape"] = shape
    if not shape or shape == "q4_lite":
        fix = kqp_fix.level(args.backend, repo)
        if fix is not None:
            build_meta["kqp_fix"] = fix
    if args.cuda_version:
        build_meta["cuda"] = args.cuda_version
    if args.sycl_info:
        build_meta["sycl"] = args.sycl_info

    has_cpu_vision = (stage / "strata-vision").is_file()
    has_hip_vision = (stage / "strata-vision-hip").is_file()
    if args.backend == "hip" and has_hip_vision:
        build_meta["vision"] = "gpu"
        if has_cpu_vision:
            build_meta["vision_cpu"] = "strata-vision"
        build_meta["vision_gpu"] = "strata-vision-hip"
        build_meta["vision_archs"] = list(args.archs)
    elif args.backend == "cuda" and has_cpu_vision:
        vision_archs = args.vision_archs or ";".join(
            a[3:] for a in args.archs if a.startswith("sm_")
        )
        if vision_archs:
            build_meta["vision_archs"] = vision_archs

    hipblaslt_ver: int | None = None
    if args.backend == "hip" and (not shape or shape == "q4_lite") and args.rocm_hipblaslt is not None:
        hipblaslt_ver = hipblaslt_tuning.version_from_header(args.rocm_hipblaslt)
        if hipblaslt_ver is not None:
            build_meta["hipblaslt_version"] = hipblaslt_ver

    (stage / "BUILD.json").write_text(json.dumps(build_meta, indent=1) + "\n", encoding="utf-8")

    if hipblaslt_ver is not None:
        tables_dir = repo / "terminal" / "tools" / "hip"
        copied = hipblaslt_tuning.stage_tables(stage, args.archs, hipblaslt_ver, tables_dir)
        print(
            f"hipBLASLt {hipblaslt_ver}: "
            + (", ".join(copied) if copied else "no matching tuning tables; omitting tuning/")
        )

    folder_name = f"{version}-{args.platform}-{args.backend}" + (f"-{args.variant}" if args.variant else "")
    args.out.mkdir(parents=True, exist_ok=True)
    folder = args.out / folder_name
    if folder.exists():
        raise SystemExit(f"destination already exists: {folder}")
    folder.mkdir(parents=True)

    chosen = _collect_regular_files(stage, entrypoint, ec.MANIFEST)
    files = []
    for rel in chosen:
        src_path = stage / rel
        dst_path = folder / rel
        dst_path.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src_path, dst_path)
        files.append({"path": rel, "sha256": _sha256(dst_path), "bytes": dst_path.stat().st_size})

    for exe_name in (entrypoint, "strata-vision", "strata-vision-hip"):
        target = folder / exe_name
        if target.is_file():
            target.chmod(0o755)

    comp_id = shape_engine.component_id(shape) if shape else ec.COMPONENT_ID
    manifest: dict = {
        "schema_version": ec.SCHEMA_VERSION,
        "id": comp_id,
        "name": comp_id,
        "version": version,
        "platform": args.platform,
        "backend": args.backend,
        "archs": list(args.archs),
        "min_driver": min_driver,
        "build_id": args.build_id,
        "entrypoint": entrypoint,
        "files": files,
        "signature": None,
    }
    if shape:
        manifest["shape"] = shape
    words = package_engine.capability_words(
        shape,
        args.backend,
        args.features,
        has_reader=any(rel in package_engine.READER_NAMES for rel in chosen),
    )
    if words:
        manifest["features"] = words
    if args.variant:
        manifest["variant"] = args.variant
    if args.min_runtime:
        manifest["min_runtime"] = args.min_runtime
    if args.notes:
        manifest["notes"] = args.notes

    (folder / ec.MANIFEST).write_text(json.dumps(manifest, indent=1) + "\n", encoding="utf-8")

    component = ec.read_manifest_any(folder)
    ec.verify(component, full=True)
    if hipblaslt_ver is not None:
        problems = hipblaslt_tuning.check_stage(folder, tuple(args.archs))
        if problems:
            raise SystemExit("hipBLASLt stage check failed:\n  " + "\n  ".join(problems))

    print(f"packaged {folder} ({len(files)} files, id={comp_id})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
