#!/usr/bin/env python3
"""统一客户端发布脚本：支持版本跳过检查、校验和/更新清单生成与不可变资产发布。"""

from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time


SEMVER = re.compile(
    r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
    r"(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?"
    r"(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$"
)
STABLE_SEMVER = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")
PLATFORM_LABEL = {"macos": "macOS", "windows": "Windows", "android": "Android"}


def run(*args: str, capture: bool = False, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        args,
        check=check,
        text=True,
        encoding="utf-8",
        errors="replace",
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
    )


def write_github_outputs(**values: object) -> None:
    output_file = os.environ.get("GITHUB_OUTPUT")
    if not output_file:
        return
    with Path(output_file).open("a", encoding="utf-8") as handle:
        for key, value in values.items():
            if value is not None:
                handle.write(f"{key}={value}\n")


def read_unified_version(version_file: Path = Path("VERSION")) -> tuple[str, int]:
    version = version_file.read_text(encoding="utf-8").strip()
    match = STABLE_SEMVER.fullmatch(version)
    if not match:
        raise SystemExit(f"根目录 VERSION 必须是 x.y.z 稳定语义化版本号：{version}")
    major, minor, patch = (int(match.group(i)) for i in (1, 2, 3))
    return version, major * 10000 + minor * 100 + patch


def expected_asset_names(platform: str, version: str) -> list[str]:
    if platform == "macos":
        return [f"PurePaste-{version}-arm64.dmg"]
    if platform == "windows":
        return [
            f"PurePaste-{version}-win-x64-setup.exe",
            f"PurePaste-{version}-win-x64-portable.exe",
        ]
    return [f"PurePaste-{version}-arm64-v8a.apk"]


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


def release_assets(tag: str, *, allow_missing: bool = False) -> dict[str, dict[str, object]]:
    response = run(
        "gh", "api",
        f"repos/{os.environ['GITHUB_REPOSITORY']}/releases/tags/{tag}",
        capture=True,
        check=not allow_missing,
    )
    if response.returncode != 0:
        return {}
    payload = json.loads(response.stdout)
    return {asset["name"]: asset for asset in payload.get("assets", [])}


def download_release_asset(tag: str, name: str, directory: Path) -> Path:
    run("gh", "release", "download", tag, "--pattern", name, "--dir", str(directory), "--clobber")
    path = directory / name
    if not path.is_file():
        raise SystemExit(f"远端 Release 未下载到预期资产：{name}")
    return path


def verify_release_asset(
    tag: str, path: Path, expected_digest: str, directory: Path, *, attempts: int = 5
) -> None:
    last_error: str | None = None
    for attempt in range(1, max(1, attempts) + 1):
        try:
            if path.name not in release_assets(tag):
                last_error = f"远端 Release 缺少预期资产：{tag}/{path.name}"
            else:
                remote_path = download_release_asset(tag, path.name, directory)
                remote_digest = sha256(remote_path)
                if remote_digest == expected_digest:
                    return
                last_error = (
                    f"远端资产 SHA-256 不一致：{tag}/{path.name} "
                    f"local={expected_digest} remote={remote_digest}"
                )
        except (subprocess.CalledProcessError, SystemExit) as error:
            last_error = str(error)

        if attempt < attempts:
            delay = min(1.5 * attempt, 5.0)
            print(
                f"回拉校验 {tag}/{path.name} 第 {attempt}/{attempts} 次未命中"
                f"（{last_error}），{delay:.1f}s 后重试..."
            )
            time.sleep(delay)

    raise SystemExit(last_error or f"远端资产校验失败：{tag}/{path.name}")


def ensure_immutable_release_asset(tag: str, path: Path, directory: Path) -> str:
    local_digest = sha256(path)
    if path.name in release_assets(tag):
        verify_release_asset(tag, path, local_digest, directory)
        print(f"复用摘要一致的既有版本资产：{tag}/{path.name}")
        return local_digest

    # 版本化资产严格不可变：并发冲突直接报错，绝不覆写已发布安装包。
    run("gh", "release", "upload", tag, str(path))
    verify_release_asset(tag, path, local_digest, directory)
    return local_digest


def replace_release_asset_safely(
    tag: str, path: Path, backup: Path | None, verification_directory: Path
) -> None:
    expected_digest = sha256(path)
    try:
        command = ["gh", "release", "upload", tag, str(path)]
        if backup is not None:
            command.append("--clobber")
        run(*command)
        verify_release_asset(tag, path, expected_digest, verification_directory)
    except (subprocess.CalledProcessError, SystemExit) as upload_error:
        if backup is None:
            raise
        backup_digest = sha256(backup)
        try:
            run("gh", "release", "upload", tag, str(backup), "--clobber")
            verify_release_asset(tag, backup, backup_digest, verification_directory)
        except (subprocess.CalledProcessError, SystemExit) as restore_error:
            raise SystemExit(
                f"新清单上传失败，且旧清单恢复失败：{restore_error}"
            ) from restore_error
        raise SystemExit(f"新清单上传失败，已恢复旧清单：{upload_error}") from upload_error


def manifest_values(platform: str, manifest: dict[str, object]) -> tuple[str, int | None, str]:
    if platform == "macos":
        return str(manifest["version"]), None, str(manifest["sha256"])
    section = manifest[platform]
    if not isinstance(section, dict):
        raise SystemExit(f"{platform} 更新清单结构无效")
    if platform == "android":
        return str(section["version_name"]), int(section["version_code"]), str(section["sha256"])
    return str(section["version"]), None, str(section["sha256"])


def build_release_notes(platform: str, version: str) -> str:
    try:
        prev_tag = subprocess.check_output(
            ["git", "describe", "--tags", "--abbrev=0", "--match", "v*", "HEAD^"],
            text=True, stderr=subprocess.DEVNULL,
        ).strip()
        rev_args = [f"{prev_tag}..HEAD"]
    except Exception:
        rev_args = ["-n", "5"]

    for paths in ([platform, "spec"], ["macos", "windows", "android", "spec"]):
        cmd = ["git", "log", *rev_args, "--no-merges", "--pretty=format:- %s", "--", *paths]
        try:
            lines = [
                line.strip()
                for line in subprocess.check_output(cmd, text=True, stderr=subprocess.DEVNULL).splitlines()
                if line.strip()
            ]
            if lines:
                return "\n".join(lines[:10])
        except Exception:
            pass
    return f"PurePaste {version} {PLATFORM_LABEL[platform]} 更新"


def command_check_skip(platform: str) -> None:
    version, version_code = read_unified_version()
    asset_names = expected_asset_names(platform, version)
    assets = release_assets(f"v{version}", allow_missing=True) if os.environ.get("GITHUB_REPOSITORY") else {}
    skip = all(name in assets for name in asset_names)
    if skip:
        print(f"v{version} 的 {', '.join(asset_names)} 已全部发布，跳过重复构建。")
    write_github_outputs(
        skip="true" if skip else "false",
        version=version,
        version_code=version_code,
    )


def command_prepare_manifest(
    platform: str,
    asset_path: Path,
    manifest_path: Path | None,
    variant: str,
    portable_asset_path: Path | None = None,
) -> None:
    if not asset_path.is_file():
        raise SystemExit(f"待生成清单的安装包不存在：{asset_path}")
    if platform == "windows" and variant == "release":
        if portable_asset_path is None or not portable_asset_path.is_file():
            raise SystemExit(f"Windows 正式版必须提供便携单文件 --portable-asset：{portable_asset_path}")
    version, version_code = read_unified_version()
    parse_semver(version)

    digest = sha256(asset_path)
    size = asset_path.stat().st_size

    if variant == "release":
        if manifest_path is None:
            raise SystemExit("正式版必须指定 --manifest 输出路径")
        server_url = os.environ["GITHUB_SERVER_URL"].rstrip("/")
        repo = os.environ["GITHUB_REPOSITORY"]
        download_url = f"{server_url}/{repo}/releases/download/v{version}/{asset_path.name}"
        notes = build_release_notes(platform, version)
        pub_date = datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00", "Z")
        if platform == "macos":
            manifest: dict[str, object] = {
                "protocol_version": 3,
                "version": version,
                "url": download_url,
                "sha256": digest,
                "size": size,
                "arch": "arm64",
                "channel": "beta" if "-" in version.split("+", 1)[0] else "stable",
                "notes": notes,
                "pub_date": pub_date,
            }
        elif platform == "windows":
            assert portable_asset_path is not None
            portable_digest = sha256(portable_asset_path)
            portable_size = portable_asset_path.stat().st_size
            portable_url = f"{server_url}/{repo}/releases/download/v{version}/{portable_asset_path.name}"
            manifest = {
                "protocol_version": 3,
                "version": version,
                "url": download_url,
                "sha256": digest,
                "size": size,
                "notes": notes,
                "pub_date": pub_date,
                "windows": {
                    "version": version,
                    "download_url": download_url,
                    "sha256": digest,
                    "size": size,
                    "package_type": "installer",
                    "notes_zh_cn": notes,
                    "prerelease": False,
                    "variants": {
                        "installer": {
                            "download_url": download_url,
                            "sha256": digest,
                            "size": size,
                            "package_type": "installer",
                        },
                        "portable": {
                            "download_url": portable_url,
                            "sha256": portable_digest,
                            "size": portable_size,
                            "package_type": "self_contained",
                        },
                    },
                },
            }
        else:
            manifest = {
                "protocol_version": 3,
                "version": version,
                "version_code": version_code,
                "url": download_url,
                "sha256": digest,
                "size": size,
                "notes": notes,
                "pub_date": pub_date,
                "android": {
                    "version_name": version,
                    "version_code": version_code,
                    "apk_url": download_url,
                    "sha256": digest,
                    "size": size,
                    "release_notes_zh": notes,
                    "prerelease": False,
                },
            }
        manifest_path.parent.mkdir(parents=True, exist_ok=True)
        manifest_path.write_text(
            json.dumps(manifest, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
    else:
        print("::notice::Debug 产物只作为 workflow artifact，不生成或发布正式升级清单")

    write_github_outputs(
        version=version,
        version_code=version_code,
        sha256=digest,
        asset_path=asset_path.as_posix(),
    )


def command_publish(arguments: argparse.Namespace) -> None:
    for name in ("GH_TOKEN", "GITHUB_REPOSITORY", "GITHUB_SHA"):
        if not os.environ.get(name):
            raise SystemExit(f"缺少发布环境变量：{name}")
    for path in (arguments.asset, arguments.manifest):
        if not path.is_file():
            raise SystemExit(f"发布文件不存在：{path}")
    if arguments.portable_asset is not None and not arguments.portable_asset.is_file():
        raise SystemExit(f"便携版发布文件不存在：{arguments.portable_asset}")

    local_digest = sha256(arguments.asset)
    manifest = json.loads(arguments.manifest.read_text(encoding="utf-8"))
    manifest_version, manifest_code, manifest_digest = manifest_values(arguments.platform, manifest)
    if manifest_version != arguments.version or manifest_digest != local_digest:
        raise SystemExit("更新清单中的版本或 SHA-256 与本地发布资产不一致")
    if arguments.platform == "android" and manifest_code != arguments.version_code:
        raise SystemExit("Android 更新清单 version_code 与构建版本不一致")
    if arguments.portable_asset is not None:
        portable_digest = sha256(arguments.portable_asset)
        portable_manifest_digest = (
            manifest.get("windows", {}).get("variants", {}).get("portable", {}).get("sha256")
        )
        if portable_manifest_digest != portable_digest:
            raise SystemExit("更新清单中的便携版 SHA-256 与本地便携版资产不一致")

    version_tag = f"v{arguments.version}"
    ensure_release(version_tag, f"PurePaste {arguments.version}")

    with tempfile.TemporaryDirectory(prefix="purepaste-release-") as temporary:
        temp = Path(temporary)
        installer_digest = ensure_immutable_release_asset(version_tag, arguments.asset, temp)

        # 修改更新清单前立刻回拉安装包核验，确保远端字节完整可读。
        verify_release_asset(version_tag, arguments.asset, installer_digest, temp)

        if arguments.portable_asset is not None:
            p_digest = ensure_immutable_release_asset(version_tag, arguments.portable_asset, temp)
            verify_release_asset(version_tag, arguments.portable_asset, p_digest, temp)

        manifest_tag = "updates"
        ensure_release(manifest_tag, "PurePaste 稳定更新清单", prerelease=True)
        existing_assets = release_assets(manifest_tag)
        old_path = None
        if arguments.manifest.name in existing_assets:
            backup_directory = temp / "manifest-backup"
            backup_directory.mkdir()
            old_path = download_release_asset(
                manifest_tag, arguments.manifest.name, backup_directory
            )
            old_manifest = json.loads(old_path.read_text(encoding="utf-8"))
            old_version, old_code, _ = manifest_values(arguments.platform, old_manifest)
            if arguments.platform == "android":
                if old_code is None or arguments.version_code is None:
                    raise SystemExit("Android 单调版本校验缺少 version_code")
                if arguments.version_code < old_code:
                    raise SystemExit(
                        f"拒绝用旧 Android 版本覆盖更新清单：{arguments.version_code} < {old_code}"
                    )
                if arguments.version_code == old_code and arguments.version != old_version:
                    raise SystemExit(
                        "拒绝用不同 version_name 复用当前 Android version_code："
                        f"{arguments.version} != {old_version}"
                    )
            else:
                version_order = compare_semver(arguments.version, old_version)
                if version_order < 0:
                    raise SystemExit(
                        f"拒绝用旧版本覆盖更新清单：{arguments.version} < {old_version}"
                    )
                if version_order == 0 and arguments.version != old_version:
                    raise SystemExit(
                        "拒绝用不同版本字符串复用当前语义化版本优先级："
                        f"{arguments.version} != {old_version}"
                    )

        # 只有不可变安装包的远端摘要和单调版本复核均通过后，才更新独立 updates 标签下的清单（不在版本 Release 重复放 update.json）。
        verification_directory = temp / "manifest-verification"
        verification_directory.mkdir()
        replace_release_asset_safely(
            manifest_tag, arguments.manifest, old_path, verification_directory
        )

    print(f"已发布 {arguments.platform} {arguments.version}，远端 SHA-256={local_digest}")


def main() -> None:
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    if hasattr(sys.stderr, "reconfigure"):
        sys.stderr.reconfigure(encoding="utf-8", errors="replace")

    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--action",
        choices=("publish", "check-skip", "prepare-manifest"),
        default="publish",
    )
    parser.add_argument("--platform", choices=("macos", "windows", "android"), required=True)
    parser.add_argument("--version")
    parser.add_argument("--version-code", type=int)
    parser.add_argument("--asset", type=Path)
    parser.add_argument("--portable-asset", type=Path)
    parser.add_argument("--manifest", type=Path)
    parser.add_argument("--variant", choices=("release", "debug"), default="release")
    arguments = parser.parse_args()

    if arguments.action == "check-skip":
        command_check_skip(arguments.platform)
    elif arguments.action == "prepare-manifest":
        if arguments.asset is None:
            raise SystemExit("--action prepare-manifest 必须提供 --asset")
        command_prepare_manifest(
            arguments.platform,
            arguments.asset,
            arguments.manifest,
            arguments.variant,
            arguments.portable_asset,
        )
    else:
        if not arguments.version or arguments.asset is None or arguments.manifest is None:
            raise SystemExit("发布模式必须提供 --version、--asset 和 --manifest")
        command_publish(arguments)


if __name__ == "__main__":
    main()
