#!/usr/bin/env python3
"""发布客户端资产，并在更新清单覆盖前执行远端摘要与版本单调校验。"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile


SEMVER = re.compile(
    r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
    r"(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?"
    r"(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$"
)


def run(*args: str, capture: bool = False, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        args,
        check=check,
        text=True,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
    )


def ensure_release(tag: str, title: str, *, prerelease: bool = False) -> None:
    viewed = run("gh", "release", "view", tag, check=False, capture=True)
    if viewed.returncode == 0:
        return
    command = [
        "gh", "release", "create", tag,
        "--target", os.environ["GITHUB_SHA"],
        "--title", title,
        "--notes", "PurePaste 自动发布资产。",
    ]
    if prerelease:
        command.append("--prerelease")
    created = run(*command, check=False, capture=True)
    if created.returncode != 0:
        # 三端任务可能同时创建同一 Release；只接受竞态后确实已经存在。
        run("gh", "release", "view", tag)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def parse_semver(value: str) -> tuple[tuple[int, int, int], list[str] | None]:
    match = SEMVER.fullmatch(value)
    if not match:
        raise SystemExit(f"不支持的语义化版本号：{value}")
    prerelease = match.group(4).split(".") if match.group(4) else None
    if prerelease:
        for identifier in prerelease:
            if identifier.isdigit() and len(identifier) > 1 and identifier.startswith("0"):
                raise SystemExit(f"预发布数字标识不能有前导零：{value}")
    return (int(match.group(1)), int(match.group(2)), int(match.group(3))), prerelease


def compare_identifiers(left: list[str] | None, right: list[str] | None) -> int:
    if left is None or right is None:
        if left is right:
            return 0
        return 1 if left is None else -1
    for lhs, rhs in zip(left, right):
        if lhs == rhs:
            continue
        lhs_numeric, rhs_numeric = lhs.isdigit(), rhs.isdigit()
        if lhs_numeric and rhs_numeric:
            return (int(lhs) > int(rhs)) - (int(lhs) < int(rhs))
        if lhs_numeric != rhs_numeric:
            return -1 if lhs_numeric else 1
        return (lhs > rhs) - (lhs < rhs)
    return (len(left) > len(right)) - (len(left) < len(right))


def compare_semver(left: str, right: str) -> int:
    left_core, left_pre = parse_semver(left)
    right_core, right_pre = parse_semver(right)
    if left_core != right_core:
        return (left_core > right_core) - (left_core < right_core)
    return compare_identifiers(left_pre, right_pre)


def release_assets(tag: str) -> dict[str, dict[str, object]]:
    response = run(
        "gh", "api",
        f"repos/{os.environ['GITHUB_REPOSITORY']}/releases/tags/{tag}",
        capture=True,
    )
    payload = json.loads(response.stdout)
    return {asset["name"]: asset for asset in payload.get("assets", [])}


def download_release_asset(tag: str, name: str, directory: Path) -> Path:
    run("gh", "release", "download", tag, "--pattern", name, "--dir", str(directory), "--clobber")
    path = directory / name
    if not path.is_file():
        raise SystemExit(f"远端 Release 未下载到预期资产：{name}")
    return path


def manifest_values(platform: str, manifest: dict[str, object]) -> tuple[str, int | None, str]:
    if platform == "macos":
        return str(manifest["version"]), None, str(manifest["sha256"])
    section = manifest[platform]
    if not isinstance(section, dict):
        raise SystemExit(f"{platform} 更新清单结构无效")
    if platform == "android":
        return str(section["version_name"]), int(section["version_code"]), str(section["sha256"])
    return str(section["version"]), None, str(section["sha256"])


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--platform", choices=("macos", "windows", "android"), required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--version-code", type=int)
    parser.add_argument("--asset", type=Path, required=True)
    parser.add_argument("--checksum", type=Path, required=True)
    parser.add_argument("--manifest", type=Path, required=True)
    arguments = parser.parse_args()

    for name in ("GH_TOKEN", "GITHUB_REPOSITORY", "GITHUB_SHA"):
        if not os.environ.get(name):
            raise SystemExit(f"缺少发布环境变量：{name}")
    for path in (arguments.asset, arguments.checksum, arguments.manifest):
        if not path.is_file():
            raise SystemExit(f"发布文件不存在：{path}")

    local_digest = sha256(arguments.asset)
    manifest = json.loads(arguments.manifest.read_text(encoding="utf-8"))
    manifest_version, manifest_code, manifest_digest = manifest_values(arguments.platform, manifest)
    if manifest_version != arguments.version or manifest_digest != local_digest:
        raise SystemExit("更新清单中的版本或 SHA-256 与本地发布资产不一致")
    if arguments.platform == "android" and manifest_code != arguments.version_code:
        raise SystemExit("Android 更新清单 version_code 与构建版本不一致")

    version_tag = f"v{arguments.version}"
    ensure_release(version_tag, f"PurePaste {arguments.version}")
    run(
        "gh", "release", "upload", version_tag,
        str(arguments.asset), str(arguments.checksum), "--clobber",
    )

    with tempfile.TemporaryDirectory(prefix="purepaste-release-") as temporary:
        temp = Path(temporary)
        remote_asset = download_release_asset(version_tag, arguments.asset.name, temp)
        remote_digest = sha256(remote_asset)
        if remote_digest != local_digest:
            raise SystemExit(
                f"远端资产 SHA-256 不一致：local={local_digest} remote={remote_digest}"
            )

        manifest_tag = "updates"
        ensure_release(manifest_tag, "PurePaste 稳定更新清单", prerelease=True)
        existing_assets = release_assets(manifest_tag)
        if arguments.manifest.name in existing_assets:
            old_path = download_release_asset(manifest_tag, arguments.manifest.name, temp)
            old_manifest = json.loads(old_path.read_text(encoding="utf-8"))
            old_version, old_code, _ = manifest_values(arguments.platform, old_manifest)
            if arguments.platform == "android":
                if old_code is None or arguments.version_code is None:
                    raise SystemExit("Android 单调版本校验缺少 version_code")
                if arguments.version_code < old_code:
                    raise SystemExit(
                        f"拒绝用旧 Android 版本覆盖更新清单：{arguments.version_code} < {old_code}"
                    )
            elif compare_semver(arguments.version, old_version) < 0:
                raise SystemExit(
                    f"拒绝用旧版本覆盖更新清单：{arguments.version} < {old_version}"
                )

        # 只有远端安装包摘要和单调版本均通过后，才发布/覆盖正式更新清单。
        run("gh", "release", "upload", version_tag, str(arguments.manifest), "--clobber")
        run("gh", "release", "upload", manifest_tag, str(arguments.manifest), "--clobber")

    print(f"已发布 {arguments.platform} {arguments.version}，远端 SHA-256={local_digest}")


if __name__ == "__main__":
    main()
