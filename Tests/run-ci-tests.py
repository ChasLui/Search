#!/usr/bin/env python3
"""Build and run every Swift test in parallel; isolate cases that share native state.

Supports optional CI sharding via `--shard K/N` (1-indexed) or `SEARCH_TEST_SHARD=K/N`.
Every shard independently derives the exact same deterministic LPT partition from
`swift test --skip-build list`, guaranteeing 100% coverage with zero overlap.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

# FaviconMemoryTests selects its own SEARCH_PROBE in class setup. Store.world
# is fixed on first access, so that setup needs a fresh process to take effect.
isolated_suites = (
    "ColumnDragTests",
    "CopyAddressTabTests",
    "DownloadLifecycleTests",
    "FaviconMemoryTests",
    "FloatUnseenTests",
    "HistoryClickTests",
    "IconColumnTests",
    "IncreasedContrastTests",
    "OmniboxTransitionTests",
    "OptionClickTests",
    "PageRoomSeenTests",
    "PinStuckTests",
    "SidebarPressTests",
    "WindowDragTests",
)
isolated_set = set(isolated_suites)

# Suites that run in their own clean process (as a single-suite shard) to avoid
# WebKit data-store / cookie-store contention with earlier AppKit suites.
dedicated_suites = {
    "DownloadsOpeningTests", "MarkdownRoutingTests", "NetExtOptTests", "NewTabFieldFocusTests",
    "PDFBehindFitTests", "PDFExportTests", "PinDragTests",
    "SiteInteractionTests", "SplitZonesTests", "TabNavigationTests", "TabSwitchFocusTests",
}

# Wall-clock timing-sensitive animation/WebKit suites that run standalone after
# the parallel pool drains so CPU contention cannot stretch sub-second/1.5s assertions.
quiet_suites = {
    "ExtensionPACTests", "ExtensionProxyTests", "FrameZoomTests", "FullScreenTransitionTests",
    "PageLimitTests", "PairSeparateTests", "RowCarryTests", "SmartZoomTests", "TabPaceTests",
}

# Measured relative weights (seconds) for Longest-Processing-Time (LPT)
# scheduling so slow suites start first and shards finish together.
SUITE_WEIGHTS = {
    "HostPipeTests": 18.0,
    "ApplePasswordsTests": 13.5,
    "RowCarryTests": 12.0,
    "ExtensionPopupMotionTests": 11.0,
    "SidebarSplitDragTests": 11.0,
    "SidebarMergeTests": 11.0,
    "AgentControlTests": 11.0,
    "DataPagesTests": 10.5,
    "FilterRulesTests": 10.5,
    "FormFieldCorpusTests": 9.5,
    "ExtensionRerunTests": 9.0,
    "ExtensionSiteAccessTests": 8.5,
    "TabCaptureTests": 8.0,
    "CloseClickTests": 7.5,
    "ScreenPermissionTests": 7.0,
    "ExtensionPopupSizingTests": 7.0,
    "TabGroupDragOutTests": 6.5,
    "PinDragTests": 6.5,
    "NarrowColumnTests": 6.0,
    "UpdateNoticeTests": 6.0,
    "FrameZoomTests": 12.5,
    "PinSplitTests": 5.5,
    "PeekSkeletonTests": 5.5,
    "SharedPinReuseTests": 5.5,
    "TabSwitchFocusTests": 5.5,
    "CrashLoopTests": 5.5,
    "PinSpeakerTests": 5.0,
    "FindStageTests": 5.0,
    "HomeTilesTests": 5.0,
    "ExtensionSitePatternsTests": 5.0,
    "SpeedBenchTests": 5.0,
    "ExtensionPinOrderTests": 4.8,
    "AgentCardTests": 4.5,
    "WakeLatencyTests": 3.8,
    "PairSeparateTests": 3.5,
    "PinFolderColumnTests": 3.2,
    "RelaunchTests": 2.7,
    "FoldIconsEdgeTests": 2.6,
    "SideDividerTests": 2.2,
    "SplitZonesTests": 2.2,
    "FoldIconsSwitchTests": 1.8,
    "ApplePairingTests": 1.8,
    "MovePickedTests": 0.5,
}

ISOLATED_SUITE_WEIGHTS = {
    "IncreasedContrastTests": 2.0,
    "FloatUnseenTests": 1.8,
    "DownloadLifecycleTests": 1.5,
    "OmniboxTransitionTests": 1.5,
    "IconColumnTests": 1.2,
    "SidebarPressTests": 1.0,
    "PinStuckTests": 1.0,
    "OptionClickTests": 0.8,
}

CASE_RE = re.compile(r"^(SearchTests\.(\w+))/(test\w+)$")
EXECUTED_RE = re.compile(
    r"Test Suite 'Selected tests' (passed|failed) at .*?\n\s*Executed (\d+) tests?, with (?:\d+ tests? skipped and )?(\d+) failures?",
    re.DOTALL,
)


def parse_shard(spec: str | None) -> tuple[int, int]:
    if not spec:
        return (1, 1)
    parts = spec.strip().split("/")
    if len(parts) != 2 or not parts[0].isdigit() or not parts[1].isdigit():
        raise ValueError(f"Invalid shard spec {spec!r}; expected K/N (e.g. 1/6)")
    index, total = int(parts[0]), int(parts[1])
    if total < 1 or index < 1 or index > total:
        raise ValueError(f"Invalid shard {index}/{total}; require 1 <= K <= N")
    return (index, total)


def build_env() -> dict[str, str]:
    env = dict(os.environ)
    # DevToolsLite / DevToolsFull are separate dynamic libraries only exercised
    # when SEARCH_TEST_DEVTOOLS points to prebuilt bundles. Skipping them in
    # default test builds avoids compiling ~177 unused Swift files (~230s on CI).
    if "SEARCH_TEST_DEVTOOLS" not in env and "SEARCH_SKIP_DEVTOOLS" not in env:
        env["SEARCH_SKIP_DEVTOOLS"] = "1"
    return env


def find_xctest_bundle(env: dict[str, str]) -> Path:
    bin_path = Path(
        subprocess.check_output(
            ["swift", "build", "--show-bin-path"], env=env, text=True
        ).strip()
    )
    for preferred in ("SearchPackageTests.xctest", "SearchTests.xctest"):
        candidate = bin_path / preferred
        if candidate.is_dir():
            return candidate
    bundles = sorted(bin_path.glob("*.xctest"))
    if not bundles:
        raise RuntimeError(f"No .xctest bundle found under {bin_path}")
    return bundles[0]


def xctest_binary_fingerprint(bundle: Path) -> dict[str, object] | None:
    macos_dir = bundle / "Contents" / "MacOS"
    if not macos_dir.is_dir():
        return None
    binaries = sorted(p for p in macos_dir.iterdir() if p.is_file())
    if not binaries:
        return None
    binary = binaries[0]
    st = binary.stat()
    h = hashlib.sha256()
    with binary.open("rb") as f:
        while chunk := f.read(1 << 16):
            h.update(chunk)
    return {
        "bundle": str(bundle.resolve()),
        "binary": binary.name,
        "size": st.st_size,
        "sha256": h.hexdigest(),
    }


def list_tests_raw(env: dict[str, str], bundle: Path | None = None) -> str:
    cache_path = Path(".build/.ci-test-list.json")
    fp = xctest_binary_fingerprint(bundle) if bundle is not None else None
    if fp is not None and cache_path.is_file():
        try:
            cached = json.loads(cache_path.read_text())
            if cached.get("fingerprint") == fp and isinstance(cached.get("stdout"), str):
                return cached["stdout"]
        except Exception:
            pass
    listing = subprocess.run(
        ["swift", "test", "--skip-build", "list"],
        env=env,
        check=True,
        capture_output=True,
        text=True,
    )
    if fp is not None:
        try:
            cache_path.parent.mkdir(parents=True, exist_ok=True)
            cache_path.write_text(json.dumps({"fingerprint": fp, "stdout": listing.stdout}))
        except Exception:
            pass
    return listing.stdout


def worker_count() -> int:
    override = os.environ.get("SEARCH_TEST_JOBS")
    if override and override.isdigit() and int(override) > 0:
        return int(override)
    cpus = os.cpu_count() or 4
    if os.environ.get("CI") == "true":
        reserved_for_window_server_and_webkit = 2
        return max(1, min(cpus - reserved_for_window_server_and_webkit, 3))
    return max(2, min(cpus, 6))


def discover_tests(
    env: dict[str, str], bundle: Path | None = None
) -> tuple[list[tuple[str, str]], dict[str, list[str]], list[str]]:
    raw_listing = list_tests_raw(env, bundle=bundle)
    isolated_cases: list[tuple[str, str]] = []
    main_suites: dict[str, list[str]] = {}
    swift_testing_lines: list[str] = []

    for raw in raw_listing.splitlines():
        line = raw.strip()
        if not line:
            continue
        m = CASE_RE.fullmatch(line)
        if not m:
            if not line.startswith("SearchTests."):
                continue
            swift_testing_lines.append(line)
            continue
        suite_full, suite_name, _method = m.groups()
        if suite_name in isolated_set:
            isolated_cases.append((suite_name, line))
        else:
            main_suites.setdefault(suite_full, []).append(line)

    for suite in isolated_suites:
        if not any(s == suite for s, _ in isolated_cases):
            raise RuntimeError(f"No isolated tests found for {suite}")

    isolated_cases.sort(key=lambda item: (item[0], item[1]))
    for suite_full in main_suites:
        main_suites[suite_full].sort()
    return isolated_cases, main_suites, sorted(swift_testing_lines)


def partition_for_ci_shards(
    isolated_cases: list[tuple[str, str]],
    main_suites: dict[str, list[str]],
    ci_shard_total: int,
) -> list[tuple[list[tuple[str, str]], dict[str, list[str]]]]:
    """Deterministically assign every suite and isolated case to exactly one CI shard."""
    if ci_shard_total == 1:
        return [(isolated_cases, main_suites)]

    # Build atomic work units: each non-isolated suite is one unit; each isolated
    # case is one unit so all 14 isolated suites distribute evenly across CI shards.
    units: list[tuple[float, str, str, object]] = []
    for suite_full, cases in main_suites.items():
        short_name = suite_full.split(".", 1)[1]
        weight = SUITE_WEIGHTS.get(short_name, max(0.05, 0.02 * len(cases)))
        units.append((weight, f"suite:{suite_full}", "suite", (suite_full, cases)))
    for suite_name, case in isolated_cases:
        weight = ISOLATED_SUITE_WEIGHTS.get(suite_name, 0.8)
        units.append((weight, f"iso:{case}", "iso", (suite_name, case)))

    # Sort deterministically: heaviest first, then canonical key.
    units.sort(key=lambda item: (-item[0], item[1]))

    loads = [0.0] * ci_shard_total
    buckets: list[tuple[list[tuple[str, str]], dict[str, list[str]]]] = [
        ([], {}) for _ in range(ci_shard_total)
    ]
    for weight, _key, kind, payload in units:
        idx = min(range(ci_shard_total), key=lambda i: (loads[i], i))
        loads[idx] += weight
        iso_list, suite_map = buckets[idx]
        if kind == "suite":
            suite_full, cases = payload  # type: ignore[misc]
            suite_map[suite_full] = cases
        else:
            iso_list.append(payload)  # type: ignore[arg-type]

    return buckets


def build_local_jobs(
    isolated_cases: list[tuple[str, str]],
    main_suites: dict[str, list[str]],
    workers: int,
    pid: int,
) -> tuple[list[tuple[float, str, str, str | None, int]], list[tuple[float, str, str, str | None, int]], int]:
    special_suites = dedicated_suites | quiet_suites
    shared_suites = {
        k: v for k, v in main_suites.items() if k.split(".", 1)[1] not in special_suites
    }
    shard_count = min(len(shared_suites), max(workers * 2, 4)) if shared_suites else 0
    shards: list[tuple[float, list[str], int]] = [(0.0, [], 0) for _ in range(shard_count)]
    weighted_suites = []
    for suite_full, cases in shared_suites.items():
        short_name = suite_full.split(".", 1)[1]
        weight = SUITE_WEIGHTS.get(short_name, max(0.05, 0.02 * len(cases)))
        weighted_suites.append((weight, suite_full, len(cases)))
    weighted_suites.sort(key=lambda item: (-item[0], item[1]))

    for weight, suite_full, count in weighted_suites:
        idx = min(range(shard_count), key=lambda i: (shards[i][0], i))
        w_cur, names, c_cur = shards[idx]
        names.append(suite_full)
        shards[idx] = (w_cur + weight, names, c_cur + count)

    jobs: list[tuple[float, str, str, str | None, int]] = []
    for short_name in sorted(dedicated_suites):
        suite_full = f"SearchTests.{short_name}"
        if suite_full in main_suites:
            cases = main_suites[suite_full]
            weight = SUITE_WEIGHTS.get(short_name, max(0.5, 0.05 * len(cases)))
            jobs.append((weight, f"dedicated: {suite_full} ({len(cases)} tests)", suite_full, None, len(cases)))
    for idx, (weight, names, count) in enumerate(shards):
        if not names:
            continue
        jobs.append((weight, f"shard-{idx + 1} ({len(names)} suites, {count} tests)", ",".join(names), None, count))

    for idx, (suite_name, case) in enumerate(isolated_cases):
        weight = ISOLATED_SUITE_WEIGHTS.get(suite_name, 0.8)
        jobs.append((weight, f"isolated: {case}", case, f"ci-isolated-{pid}-{idx}", 1))

    # Schedule heaviest jobs first across a single unified worker pool.
    jobs.sort(key=lambda item: (-item[0], item[1]))

    quiet_jobs: list[tuple[float, str, str, str | None, int]] = []
    for short_name in sorted(quiet_suites):
        suite_full = f"SearchTests.{short_name}"
        if suite_full in main_suites:
            cases = main_suites[suite_full]
            weight = SUITE_WEIGHTS.get(short_name, max(0.5, 0.05 * len(cases)))
            quiet_jobs.append((weight, f"quiet: {suite_full} ({len(cases)} tests)", suite_full, None, len(cases)))

    return jobs, quiet_jobs, shard_count


def run_xctest(
    label: str,
    spec: str,
    bundle: Path,
    probe: str | None,
    expected_count: int,
    timeout: int = 180,
) -> dict:
    env = dict(os.environ)
    if probe is not None:
        env["SEARCH_PROBE"] = probe
    t0 = time.monotonic()
    try:
        proc = subprocess.run(
            ["xcrun", "xctest", "-XCTest", spec, str(bundle)],
            env=env,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
        returncode = proc.returncode
        combined = proc.stdout + (("\n" + proc.stderr) if proc.stderr else "")
    except subprocess.TimeoutExpired as exc:
        returncode = -1
        out = (exc.stdout.decode(errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or ""))
        err = (exc.stderr.decode(errors="replace") if isinstance(exc.stderr, bytes) else (exc.stderr or ""))
        combined = f"TIMEOUT after {timeout}s\n{out}\n{err}"
    elapsed = time.monotonic() - t0
    m = EXECUTED_RE.search(combined)
    executed = int(m.group(2)) if m else 0
    failures = int(m.group(3)) if m else (0 if returncode == 0 else 1)
    ok = returncode == 0 and failures == 0 and executed == expected_count
    return {
        "label": label,
        "ok": ok,
        "returncode": returncode,
        "executed": executed,
        "expected": expected_count,
        "failures": failures,
        "elapsed": elapsed,
        "output": combined,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Build and run Search XCTest suites in parallel.")
    parser.add_argument(
        "--shard",
        default=os.environ.get("SEARCH_TEST_SHARD"),
        help="Run only CI shard K/N (1-indexed, e.g. 1/8). Defaults to all tests.",
    )
    parser.add_argument(
        "--verify-sharding",
        type=int,
        default=0,
        help="Verify deterministic partitioning across N shards without running tests.",
    )
    args = parser.parse_args(argv)
    shard_index, shard_total = parse_shard(args.shard)

    t_start = time.monotonic()
    env = build_env()

    if args.verify_sharding > 0:
        iso, suites, st = discover_tests(env)
        buckets = partition_for_ci_shards(iso, suites, args.verify_sharding)
        all_cases = {c for _, c in iso} | {c for cs in suites.values() for c in cs}
        seen: set[str] = set()
        for i, (b_iso, b_suites) in enumerate(buckets, 1):
            shard_cases = {c for _, c in b_iso} | {c for cs in b_suites.values() for c in cs}
            dup = seen & shard_cases
            if dup:
                raise RuntimeError(f"Duplicate cases in shard {i}: {sorted(dup)[:5]}")
            seen |= shard_cases
            w = sum(SUITE_WEIGHTS.get(k.split(".", 1)[1], max(0.05, 0.02 * len(v))) for k, v in b_suites.items())
            w += sum(ISOLATED_SUITE_WEIGHTS.get(s, 0.8) for s, _ in b_iso)
            print(
                f"CI shard {i}/{args.verify_sharding}: {len(b_suites):3d} suites, "
                f"{len(b_iso):2d} isolated, {len(shard_cases):4d} cases, est_weight={w:5.1f}s"
            )
        if seen != all_cases:
            missing = all_cases - seen
            raise RuntimeError(f"Missing {len(missing)} cases across shards: {sorted(missing)[:5]}")
        print(f"Verified exact partition: {len(seen)}/{len(all_cases)} XCTest cases, 0 duplicates, 0 missing.")
        return 0

    run_localization = shard_index == 1
    loc_proc = subprocess.Popen([sys.executable, "Tests/check-localization.py"]) if run_localization else None

    build_cmd = ["swift", "build", "--build-tests", "--disable-index-store"]
    t_build = time.monotonic()
    build_res = subprocess.run(build_cmd, env=env)
    build_elapsed = time.monotonic() - t_build
    loc_rc = loc_proc.wait() if loc_proc is not None else 0

    if build_res.returncode != 0:
        print(f"Build failed (exit {build_res.returncode}) after {build_elapsed:.1f}s", flush=True)
        return 1

    bundle = find_xctest_bundle(env)
    all_isolated, all_main_suites, swift_testing_lines = discover_tests(env, bundle=bundle)
    buckets = partition_for_ci_shards(all_isolated, all_main_suites, shard_total)
    isolated_cases, main_suites = buckets[shard_index - 1]

    workers = worker_count()
    jobs, quiet_jobs, local_shard_count = build_local_jobs(isolated_cases, main_suites, workers, os.getpid())

    total_expected = sum(job[4] for job in jobs) + sum(job[4] for job in quiet_jobs)
    shard_tag = f" [CI shard {shard_index}/{shard_total}]" if shard_total > 1 else ""
    print(
        f"Built {bundle.name} in {build_elapsed:.1f}s; running {total_expected} XCTest cases{shard_tag} "
        f"({local_shard_count} shards + {len(isolated_cases)} isolated) across {workers} workers...",
        flush=True,
    )

    t_tests = time.monotonic()
    results: list[dict] = []
    failed = loc_rc != 0

    def record(res: dict) -> None:
        nonlocal failed
        results.append(res)
        if not res["ok"]:
            failed = True
            print(
                f"FAIL {res['label']} (exit={res['returncode']}, "
                f"executed={res['executed']}/{res['expected']}, "
                f"failures={res['failures']}, {res['elapsed']:.2f}s)",
                flush=True,
            )
            print(res["output"], flush=True)

    with ThreadPoolExecutor(max_workers=workers) as pool:
        future_map = {
            pool.submit(run_xctest, label, spec, bundle, probe, expected): label
            for _weight, label, spec, probe, expected in jobs
        }
        for future in as_completed(future_map):
            record(future.result())

    for _weight, label, spec, probe, expected in quiet_jobs:
        record(run_xctest(label, spec, bundle, probe, expected))

    # If any Swift Testing cases exist in the future, run them on shard 1.
    if swift_testing_lines and shard_index == 1:
        st_res = subprocess.run(
            ["swift", "test", "--skip-build", "--disable-xctest"], env=env
        )
        failed |= st_res.returncode != 0

    tests_elapsed = time.monotonic() - t_tests
    total_executed = sum(r["executed"] for r in results)
    total_failures = sum(r["failures"] for r in results)
    if total_executed != total_expected:
        failed = True
        print(
            f"ERROR: executed test count mismatch ({total_executed} != {total_expected})",
            flush=True,
        )

    print(
        f"Finished {total_executed}/{total_expected} tests{shard_tag} ({total_failures} failures) "
        f"in {tests_elapsed:.1f}s test wall time ({time.monotonic() - t_start:.1f}s total).",
        flush=True,
    )
    print("Top 10 slowest jobs:", flush=True)
    for r in sorted(results, key=lambda item: -item["elapsed"])[:10]:
        print(f"  {r['elapsed']:6.2f}s  {r['label']}", flush=True)

    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
