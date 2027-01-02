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


def format_command_error(result: subprocess.CompletedProcess[str]) -> str:
    detail = (result.stderr or result.stdout or "").strip()
    return detail or f"exit={result.returncode}"


def is_http_404(result: subprocess.CompletedProcess[str]) -> bool:
    text = f"{result.stdout or ''}\n{result.stderr or ''}"
    lower = text.lower()
    return (
        "http 404" in lower
        or '"status":"404"' in lower
        or '"status": "404"' in lower
        or "release not found" in lower
    )


def run_gh_with_retry(
    *args: str,
    description: str,
    attempts: int = 5,
    capture: bool = False,
) -> subprocess.CompletedProcess[str]:
    """对 GitHub Releases API 偶发 5xx/并发瞬态错误执行短退避重试。"""
    last_error = ""
    for attempt in range(1, max(1, attempts) + 1):
        result = run(*args, capture=True, check=False)
        if result.returncode == 0:
            if not capture and result.stdout:
                print(result.stdout, end="")
            return result
        last_error = format_command_error(result)
        if attempt < attempts:
            delay = min(2.0 * attempt, 10.0)
            print(
                f"{description} 第 {attempt}/{attempts} 次失败（{last_error}），{delay:.1f}s 后重试...",
                file=sys.stderr,
            )
            time.sleep(delay)
    raise subprocess.CalledProcessError(1, args, output=last_error)


def write_github_outputs(**values: object) -> None:
    output_file = os.environ.get("GITHUB_OUTPUT")
    if not output_file:
        return
    with Path(output_file).open("a", encoding="utf-8") as handle:
        for key, value in values.items():
            if value is not None:
                handle.write(f"{key}={value}\n")


def read_unified_version(version_file: Path = Path("VERSION")) -> tuple[str, int]:
    """按客户端代码提交数自动递增 3.0.x 版本号，本地与多端 CI 保持一致。"""
    base_version = version_file.read_text(encoding="utf-8").strip() if version_file.is_file() else "3.0.55"
    match = STABLE_SEMVER.fullmatch(base_version)
    major, minor, base_patch = (int(match.group(i)) for i in (1, 2, 3)) if match else (3, 0, 55)
    commit_count = 0
    try:
        res = run("git", "rev-list", "--count", "HEAD", "--", "macos", "windows", "android", "spec", "scripts/ci", capture=True, check=False)
        if res.returncode == 0 and res.stdout.strip().isdigit():
            commit_count = int(res.stdout.strip())
    except Exception:
        commit_count = 0
    patch = max(base_patch, 55, commit_count - 45)
    version = f"{major}.{minor}.{patch}"
    # 扩宽位宽为 major*100000+minor*1000+patch（单 minor 容纳 999 次提交且严格高于历史 30057），避免 patch>=100 碰撞下一 minor
    return version, major * 100000 + minor * 1000 + patch


def expected_asset_names(platform: str, version: str) -> list[str]:
    if platform == "macos":
        return [f"PurePaste-{version}-arm64.dmg"]
    if platform == "windows":
        return [
            f"PurePaste-{version}-win-x64-setup.exe",
            f"PurePaste-{version}-win-x64-portable.exe",
        ]
    return [f"PurePaste-{version}-arm64-v8a.apk"]


def manifest_filename(platform: str) -> str:
    return f"{platform}-update.json"


def ensure_release(tag: str, title: str, *, prerelease: bool = False, notes: str | None = None) -> None:
    repo = os.environ.get("GITHUB_REPOSITORY", "").strip()
    view_cmd = (
        ("gh", "api", f"repos/{repo}/releases/tags/{tag}")
        if repo
        else ("gh", "release", "view", tag)
    )
    release_notes = (notes or "").strip() or (
        "PurePaste 更新清单通道（自动维护，勿手动删除）。" if tag == "updates" else build_release_notes(None, tag.lstrip("v"))
    )
    for attempt in range(1, 6):
        viewed = run(*view_cmd, check=False, capture=True)
        if viewed.returncode == 0:
            return
        if not is_http_404(viewed):
            if attempt < 5:
                delay = min(2.0 * attempt, 10.0)
                print(
                    f"查询 Release {tag} 第 {attempt}/5 次失败（{format_command_error(viewed)}），{delay:.1f}s 后重试...",
                    file=sys.stderr,
                )
                time.sleep(delay)
                continue
            raise SystemExit(f"查询 Release {tag} 失败：{format_command_error(viewed)}")

        command = [
            "gh", "release", "create", tag,
            "--target", os.environ["GITHUB_SHA"],
            "--title", title,
            "--notes", release_notes,
        ]
        if prerelease:
            command.append("--prerelease")
        created = run(*command, check=False, capture=True)
        if created.returncode == 0:
            return
        # 三端任务可能同时创建同一 Release；竞态后复查已存在即视为成功，否则按瞬态错误退避重试。
        rechecked = run(*view_cmd, check=False, capture=True)
        if rechecked.returncode == 0:
            return
        if attempt < 5:
            delay = min(2.0 * attempt, 10.0)
            print(
                f"创建 Release {tag} 第 {attempt}/5 次失败（{format_command_error(created)}），{delay:.1f}s 后重试...",
                file=sys.stderr,
            )
            time.sleep(delay)
            continue
        raise SystemExit(f"创建 Release {tag} 失败：{format_command_error(created)}")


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


def release_assets(tag: str, *, allow_missing: bool = False, attempts: int = 5) -> dict[str, dict[str, object]]:
    last_error = ""
    for attempt in range(1, max(1, attempts) + 1):
        response = run(
            "gh", "api",
            f"repos/{os.environ['GITHUB_REPOSITORY']}/releases/tags/{tag}",
            capture=True,
            check=False,
        )
        if response.returncode == 0:
            payload = json.loads(response.stdout)
            return {asset["name"]: asset for asset in payload.get("assets", [])}
        # 仅在明确 404 不存在且允许缺省时直接返回空，避免 GitHub 5xx 误判为未发布导致重复构建。
        if allow_missing and is_http_404(response):
            return {}
        last_error = format_command_error(response)
        if attempt < attempts:
            delay = min(2.0 * attempt, 10.0)
            print(
                f"查询 {tag} 资产列表第 {attempt}/{attempts} 次失败（{last_error}），{delay:.1f}s 后重试...",
                file=sys.stderr,
            )
            time.sleep(delay)
    raise SystemExit(f"查询 {tag} 资产列表失败：{last_error}")


def download_release_asset(tag: str, name: str, directory: Path) -> Path:
    run_gh_with_retry(
        "gh", "release", "download", tag, "--pattern", name, "--dir", str(directory), "--clobber",
        description=f"下载 {tag}/{name}",
        attempts=5,
    )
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
    last_error = ""
    for attempt in range(1, 6):
        if path.name in release_assets(tag):
            # 版本化资产严格不可变：若远端已存在但摘要不一致（或竞速落败），立刻报错绝不覆写。
            verify_release_asset(tag, path, local_digest, directory)
            print(f"复用摘要一致的既有版本资产：{tag}/{path.name}")
            return local_digest

        uploaded = run("gh", "release", "upload", tag, str(path), capture=True, check=False)
        if uploaded.returncode == 0:
            verify_release_asset(tag, path, local_digest, directory)
            return local_digest

        last_error = format_command_error(uploaded)
        # 若服务端超时前资产实际已落盘，下轮循环开头的存在性检查会直接核验其不可变摘要。
        if attempt < 5:
            delay = min(2.0 * attempt, 10.0)
            print(
                f"上传版本资产 {tag}/{path.name} 第 {attempt}/5 次失败（{last_error}），{delay:.1f}s 后重试...",
                file=sys.stderr,
            )
            time.sleep(delay)

    raise SystemExit(f"上传版本资产失败：{tag}/{path.name}（{last_error}）")


def replace_release_asset_safely(
    tag: str,
    path: Path,
    backup: Path | None,
    verification_directory: Path,
    platform: str,
    expected_version: str,
    expected_code: int | None,
) -> None:
    expected_digest = sha256(path)
    try:
        # 可变更新清单统一带 --clobber + 瞬态重试，容忍 GitHub API 偶发 5xx 或多端并发更新 updates 标签。
        run_gh_with_retry(
            "gh", "release", "upload", tag, str(path), "--clobber",
            description=f"上传更新清单 {tag}/{path.name}",
            attempts=5,
        )
        verify_release_asset(tag, path, expected_digest, verification_directory)
    except (subprocess.CalledProcessError, SystemExit) as upload_error:
        # 竞速校验：若远端清单已被对端并发 Runner 推进至 >= 本次版本，直接视作发布成功，严禁降级回滚为旧版 backup
        try:
            probe_dir = verification_directory / "race-probe"
            probe_dir.mkdir(exist_ok=True)
            remote_path = download_release_asset(tag, path.name, probe_dir)
            remote_manifest = json.loads(remote_path.read_text(encoding="utf-8"))
            remote_ver, remote_code, _ = manifest_values(platform, remote_manifest)
            if platform == "android":
                if remote_code is not None and expected_code is not None and remote_code >= expected_code:
                    print(f"远端更新清单已由并发任务推进至 {remote_ver} ({remote_code})，跳过回滚。")
                    return
            elif compare_semver(remote_ver, expected_version) >= 0:
                print(f"远端更新清单已由并发任务推进至 {remote_ver}，跳过回滚。")
                return
        except Exception:
            pass

        if backup is None:
            raise
        backup_digest = sha256(backup)
        try:
            run_gh_with_retry(
                "gh", "release", "upload", tag, str(backup), "--clobber",
                description=f"恢复旧更新清单 {tag}/{backup.name}",
                attempts=5,
            )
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


_SKIP_TYPES = {"ci", "build", "chore", "docs", "test", "tests", "style", "revert"}
_SKIP_SCOPES = {"ci", "build", "chore", "docs", "doc", "test", "tests", "style", "signing", "release", "deps", "workflow"}
_SKIP_PREFIXES = ("merge ", "revert ", "bump version", "release ", "wip")
_COMMIT_PREFIX_RE = re.compile(r"^([a-zA-Z]+)(?:\(([^)]*)\))?!?:\s*(.+)$")
_LEADING_VER_RE = re.compile(r"^v?\d+\.\d+(?:\.\d+)*\s*[:：\-—]?\s*")
_TRAILING_VER_RE = re.compile(r"\s*[\(（]v?\d+\.\d+(?:\.\d+)*[\)）]\s*$")
_TRAILING_BUMP_RE = re.compile(r"(?:[，,、；;]\s*|\s*并\s*)(?:升级?(?:版本号)?至|升至|发布)\s*v?\d+\.\d+(?:\.\d+)*\s*$")


def _resolve_prev_version_tag(current_version: str) -> str:
    current_tag = f"v{current_version}"
    repo = os.environ.get("GITHUB_REPOSITORY", "").strip()
    if repo and (os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")):
        res = run(
            "gh", "release", "list", "--repo", repo,
            "--exclude-drafts", "--exclude-pre-releases",
            "--limit", "15", "--json", "tagName",
            capture=True, check=False,
        )
        if res.returncode == 0 and res.stdout.strip():
            try:
                for item in json.loads(res.stdout):
                    cand = str(item.get("tagName") or "").strip()
                    if cand and cand != current_tag and STABLE_SEMVER.fullmatch(cand.lstrip("v")):
                        if run("git", "rev-parse", "--verify", "--quiet", f"{cand}^{{commit}}", capture=True, check=False).returncode == 0:
                            return cand
            except Exception:
                pass
    tags_out = run("git", "tag", "--merged", "HEAD^", "--sort=-creatordate", capture=True, check=False).stdout
    for line in tags_out.splitlines():
        cand = line.strip()
        if cand and cand != current_tag and STABLE_SEMVER.fullmatch(cand.lstrip("v")):
            return cand
    return ""


def _format_commit_notes(subjects: list[str], max_items: int = 10) -> str:
    groups: dict[str, list[str]] = {"新增": [], "修复": [], "优化": []}
    seen: set[str] = set()
    total, overflow = 0, 0
    for subj in subjects:
        s = subj.strip()
        low = s.lower()
        if not s or any(low.startswith(p) for p in _SKIP_PREFIXES):
            continue
        m = _COMMIT_PREFIX_RE.match(s)
        if m:
            ctype = m.group(1).lower()
            scope = (m.group(2) or "").strip().lower()
            text = m.group(3).strip()
            if ctype in _SKIP_TYPES or (scope and any(p.strip() in _SKIP_SCOPES for p in re.split(r"[,/]", scope))):
                continue
            bucket = "新增" if ctype == "feat" else ("修复" if ctype == "fix" else ("优化" if ctype in {"perf", "refactor", "enhance", "improve", "ui"} else ""))
            if not bucket:
                continue
        else:
            if re.match(r"^(?:ci|build|chore|docs|test|style|release)\b", low):
                continue
            bucket = "修复" if any(k in s for k in ("修复", "解决", "修正")) else ("新增" if any(k in s for k in ("新增", "支持", "添加", "上线", "引入")) else "优化")
            text = s
        text = _TRAILING_BUMP_RE.sub("", _TRAILING_VER_RE.sub("", _LEADING_VER_RE.sub("", text))).strip()
        if len(text) < 2 or text.lower() in seen:
            continue
        seen.add(text.lower())
        if total < max_items:
            groups[bucket].append(text)
            total += 1
        else:
            overflow += 1
    if total == 0:
        return ""
    parts = [
        "\n".join([f"【{k}】"] + [f"• {x}" for x in groups[k]])
        for k in ("新增", "修复", "优化")
        if groups[k]
    ]
    result = "\n\n".join(parts)
    if overflow > 0:
        result += f"\n\n• 以及其余 {overflow} 项细节优化"
    return result


def build_release_notes(platform: str | None, version: str) -> str:
    override = Path("docs") / "releases" / f"{version}.md"
    if override.is_file():
        content = override.read_text(encoding="utf-8").strip()
        if content:
            return content

    prev_tag = _resolve_prev_version_tag(version)
    rev_args = [f"{prev_tag}..HEAD"] if prev_tag else ["-n", "20"]
    path_candidates = (
        ([platform, "spec"], ["macos", "windows", "android", "spec"])
        if platform
        else (["macos", "windows", "android", "spec"], [])
    )
    for paths in path_candidates:
        cmd = ["git", "log", *rev_args, "--no-merges", "--pretty=format:%s"]
        if paths:
            cmd.extend(["--", *paths])
        try:
            subjects = [
                line.strip()
                for line in subprocess.check_output(cmd, text=True, stderr=subprocess.DEVNULL).splitlines()
                if line.strip()
            ]
            formatted = _format_commit_notes(subjects)
            if formatted:
                return formatted
        except Exception:
            pass
    return "• 常规稳定性与构建维护更新"


def is_publishable_ci_run() -> bool:
    if not all(os.environ.get(k) for k in ("GH_TOKEN", "GITHUB_REPOSITORY", "GITHUB_SHA", "GITHUB_SERVER_URL")):
        return False
    event = os.environ.get("GITHUB_EVENT_NAME", "")
    ref = os.environ.get("GITHUB_REF", "")
    return event == "workflow_dispatch" or (event == "push" and ref == "refs/heads/master")


def heal_manifest_from_published_assets(platform: str, version: str, version_code: int) -> None:
    """不可变安装包已落盘但 updates 清单因瞬态错误滞后时，基于远端既有资产原地补齐清单，绝不重编覆盖安装包。"""
    if not is_publishable_ci_run():
        return
    manifest_name = manifest_filename(platform)
    updates_assets = release_assets("updates", allow_missing=True)
    with tempfile.TemporaryDirectory(prefix="purepaste-heal-manifest-") as temporary:
        temp = Path(temporary)
        if manifest_name in updates_assets:
            current_path = download_release_asset("updates", manifest_name, temp)
            current_manifest = json.loads(current_path.read_text(encoding="utf-8"))
            cur_version, cur_code, _ = manifest_values(platform, current_manifest)
            if platform == "android":
                if cur_code is not None and cur_code >= version_code:
                    return
            elif compare_semver(cur_version, version) >= 0:
                return

        version_tag = f"v{version}"
        asset_names = expected_asset_names(platform, version)
        print(f"检测到 {version_tag} 不可变资产已就绪但 updates/{manifest_name} 滞后，正在基于既有资产自动补齐清单...")
        asset_path = download_release_asset(version_tag, asset_names[0], temp)
        portable_path = download_release_asset(version_tag, asset_names[1], temp) if len(asset_names) > 1 else None
        manifest_path = temp / "generated" / manifest_name
        write_release_manifest_file(platform, version, version_code, asset_path, manifest_path, portable_path)
        publish_args = argparse.Namespace(
            platform=platform,
            version=version,
            version_code=version_code,
            asset=asset_path,
            portable_asset=portable_path,
            manifest=manifest_path,
        )
        command_publish(publish_args)


def command_check_skip(platform: str) -> None:
    version, version_code = read_unified_version()
    asset_names = expected_asset_names(platform, version)
    assets = release_assets(f"v{version}", allow_missing=True) if os.environ.get("GITHUB_REPOSITORY") else {}
    skip = all(name in assets for name in asset_names)
    if skip:
        heal_manifest_from_published_assets(platform, version, version_code)
        print(f"v{version} 的 {', '.join(asset_names)} 已全部发布，跳过重复构建。")
    write_github_outputs(
        skip="true" if skip else "false",
        version=version,
        version_code=version_code,
    )


def write_release_manifest_file(
    platform: str,
    version: str,
    version_code: int,
    asset_path: Path,
    manifest_path: Path,
    portable_asset_path: Path | None = None,
) -> str:
    digest = sha256(asset_path)
    size = asset_path.stat().st_size
    server_url = os.environ["GITHUB_SERVER_URL"].rstrip("/")
    repo = os.environ["GITHUB_REPOSITORY"]
    download_url = f"{server_url}/{repo}/releases/download/v{version}/{asset_path.name}"
    notes = build_release_notes(platform, version)
    # 采用 HEAD 提交时间作为确定性 pub_date，确保同版本并发 Runner 生成的清单字节与 SHA-256 严格一致
    commit_iso = run("git", "show", "-s", "--format=%cI", "HEAD", capture=True, check=False).stdout.strip()
    if commit_iso:
        try:
            pub_date = (
                datetime.datetime.fromisoformat(commit_iso)
                .astimezone(datetime.timezone.utc)
                .isoformat()
                .replace("+00:00", "Z")
            )
        except ValueError:
            pub_date = datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00", "Z")
    else:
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
    return digest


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

    if variant == "release":
        if manifest_path is None:
            raise SystemExit("正式版必须指定 --manifest 输出路径")
        digest = write_release_manifest_file(
            platform, version, version_code, asset_path, manifest_path, portable_asset_path
        )
    else:
        digest = sha256(asset_path)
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
        # ensure_immutable_release_asset 内部已完成回拉 SHA-256 核验，避免重复下载大安装包
        ensure_immutable_release_asset(version_tag, arguments.asset, temp)

        if arguments.portable_asset is not None:
            ensure_immutable_release_asset(version_tag, arguments.portable_asset, temp)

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
            manifest_tag,
            arguments.manifest,
            old_path,
            verification_directory,
            arguments.platform,
            arguments.version,
            arguments.version_code,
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
        choices=("publish", "check-skip", "prepare-manifest", "print-version"),
        default="publish",
    )
    parser.add_argument("--platform", choices=("macos", "windows", "android"))
    parser.add_argument("--version")
    parser.add_argument("--version-code", type=int)
    parser.add_argument("--asset", type=Path)
    parser.add_argument("--portable-asset", type=Path)
    parser.add_argument("--manifest", type=Path)
    parser.add_argument("--variant", choices=("release", "debug"), default="release")
    arguments = parser.parse_args()

    if arguments.action == "print-version":
        version, _ = read_unified_version()
        print(version)
        return

    if not arguments.platform:
        raise SystemExit(f"--action {arguments.action} 必须提供 --platform")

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
