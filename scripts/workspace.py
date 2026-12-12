#!/usr/bin/env python3
"""DSH 工作区导出 / 导入。

DSH 的「工作区」= 一个项目目录 + 落在 `$DSH_HOME/sessions/<projectKey>/` 下的会话日志，
外加 `$DSH_HOME/storages/workspace.json` 里的登记项（路径、标题、会话顺序、归档/置顶标记）。
本脚本把这套东西打成一个可搬运的 tar.gz，并在另一台机器上合并回去。

子命令：
    list                    列出本机工作区（不落盘）
    export                  导出工作区为 .tar.gz
    inspect                 查看归档清单 / 校验每个文件的 sha256
    import                  把归档合并进本机 DSH_HOME

设计约定：
  * 只读写 DSH_HOME，不碰用户代码目录（除非显式 --with-files / --restore-files）
  * 注册表写入前备份、写入用 tmp+replace 原子替换
  * 会话 id 冲突时默认中止，`--force` 才备份旧目录后替换
  * 全程可 `--dry-run`，先出计划再动手
"""

from __future__ import annotations

import argparse
import fnmatch
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import uuid
from pathlib import Path

FORMAT = "dsh-workspace-archive"
FORMAT_VERSION = 1
REGISTRY_UNIT = {"name": "workspace", "version": 2}

# 会话目录里不参与搬运的运行时文件
SKIP_NAMES = {"session.lock"}
# 会话日志命名前缀（session-<uuid>）
SESSION_PREFIX = "session-"

DEFAULT_EXCLUDES = [
    ".git", ".hg", ".svn",
    "node_modules", ".pnpm-store",
    ".venv", "venv", "env",
    "__pycache__", ".mypy_cache", ".pytest_cache", ".ruff_cache",
    "dist", "build", "target", ".next", ".turbo",
    ".DS_Store", "Thumbs.db",
]

C_SAY = "\033[1;36m"
C_WARN = "\033[1;33m"
C_BAD = "\033[1;31m"
C_DIM = "\033[2m"
C_OFF = "\033[0m"


# ── 输出 ───────────────────────────────────────────────────────────────────────
def say(msg: str) -> None:
    print(f"{C_SAY}==> {msg}{C_OFF}")


def warn(msg: str) -> None:
    print(f"{C_WARN}[!] {msg}{C_OFF}")


def note(msg: str) -> None:
    print(f"{C_DIM}    {msg}{C_OFF}")


def die(msg: str, code: int = 1) -> "None":
    print(f"{C_BAD}[x] {msg}{C_OFF}", file=sys.stderr)
    raise SystemExit(code)


def human(n: int) -> str:
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or unit == "TB":
            return f"{n:.0f}{unit}" if unit == "B" else f"{n:.1f}{unit}"
        n /= 1024.0
    return f"{n:.1f}TB"


# ── 路径 / 编码 ────────────────────────────────────────────────────────────────
SAFE_CHARS = set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")


def project_key(cwd: str) -> str:
    """复刻 DSH 的 projectKey：分隔符折叠成 '-'，其余不安全字符转 ~XXXX。"""
    if not cwd:
        raise ValueError("cwd 不能为空")
    out = []
    sep_run = False
    for ch in cwd:
        if ch in "/\\:":
            if not sep_run:
                out.append("-")
            sep_run = True
        elif ch in SAFE_CHARS:
            out.append(ch)
            sep_run = False
        else:
            out.append("~%04X" % ord(ch))
            sep_run = False
    readable = "".join(out).lstrip("-") or "root"
    return f"--{readable[:251]}--"


def dsh_home(arg: str | None) -> Path:
    raw = arg or os.environ.get("DSH_HOME") or str(Path.home() / "dsh-home")
    home = Path(raw).expanduser().resolve()
    if not home.is_dir():
        die(f"DSH_HOME 不存在：{home}")
    return home


def sessions_root(home: Path) -> Path:
    return home / "sessions"


def registry_path(home: Path) -> Path:
    return home / "storages" / "workspace.json"


def slug(text: str, limit: int = 40) -> str:
    out = []
    for ch in text:
        if ch.isalnum() or ch in "._-":
            out.append(ch)
        elif ch in " /\\:":
            out.append("-")
    s = "".join(out).strip("._-")
    while "--" in s:
        s = s.replace("--", "-")
    return (s or "workspace")[:limit]


def dir_size(path: Path) -> int:
    total = 0
    for p in path.rglob("*"):
        if p.is_file() and not p.is_symlink():
            try:
                total += p.stat().st_size
            except OSError:
                pass
    return total


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def dir_digest(path: Path) -> str:
    """目录级摘要：按相对路径排序后串 sha256（与 mtime 无关，忽略 session.lock 等运行时文件）。"""
    h = hashlib.sha256()
    for p in sorted(x for x in path.rglob("*") if x.is_file() and x.name not in SKIP_NAMES):
        rel = p.relative_to(path).as_posix()
        h.update(rel.encode())
        h.update(sha256_file(p).encode())
    return h.hexdigest()


# ── 会话日志（zstd 帧 + header cwd） ───────────────────────────────────────────
HERE_DIR = Path(__file__).resolve().parent
SESSION_LOG_JS = HERE_DIR / "session-log.mjs"


def node_bin() -> str | None:
    return shutil.which(os.environ.get("NODE_BIN", "node"))


def log_file(session_dir: Path) -> Path | None:
    if not session_dir.is_dir():
        return None
    for p in sorted(session_dir.iterdir()):
        if p.is_file() and p.name.startswith("session.") and p.name.endswith(".zstd"):
            return p
    return None


def read_session_meta(session_dirs: list[Path]) -> dict[str, dict]:
    """批量读日志头部 → {会话目录: {cwd, preset}}。node 不可用时返回空表（调用方自行兜底）。"""
    node = node_bin()
    if node is None or not SESSION_LOG_JS.is_file():
        return {}
    files: list[str] = []
    by_file: dict[str, str] = {}
    for d in session_dirs:
        f = log_file(Path(d))
        if f is not None:
            files.append(str(f))
            by_file[str(f)] = str(Path(d))
    out: dict[str, dict] = {}
    for i in range(0, len(files), 100):
        chunk = files[i:i + 100]
        proc = subprocess.run([node, str(SESSION_LOG_JS), "cwd", *chunk],
                              capture_output=True, text=True)
        if proc.returncode != 0:
            warn(f"读会话头部失败：{(proc.stderr or '').strip()[:120]}")
            continue
        try:
            rows = json.loads(proc.stdout)
        except json.JSONDecodeError:
            continue
        for row in rows:
            key = by_file.get(row.get("file", ""))
            if key is not None:
                out[key] = {"cwd": row.get("cwd"), "preset": row.get("preset")} if row.get("ok") else {}
    return out


def rewrite_session_cwd(session_dir: Path, old: str, new: str, header_only: bool = False) -> bool:
    """把日志头部（默认还有历史文本）里的 old 换成 new，帧结构保持不变。"""
    node = node_bin()
    f = log_file(session_dir)
    if node is None or f is None:
        die("改写会话头部需要 node + scripts/session-log.mjs；改用不换路径的导入")
    argv = [node, str(SESSION_LOG_JS), "rewrite", str(f), old, new]
    if header_only:
        argv.append("--header-only")
    proc = subprocess.run(argv, capture_output=True, text=True)
    if proc.returncode != 0:
        detail = " ".join((proc.stderr or "").split())[:200]
        die(f"改写会话头部失败（{f}）：{detail}")
    try:
        info = json.loads(proc.stdout)
    except json.JSONDecodeError:
        return False
    if info.get("cwd") != new:
        die(f"改写后复核不一致：{f} cwd={info.get('cwd')} != {new}")
    return True


# ── 注册表 ────────────────────────────────────────────────────────────────────
def empty_registry() -> dict:
    return {
        "unit": dict(REGISTRY_UNIT),
        "global": {
            "initialized": True,
            "workspaceIds": [],
            "archivedSessionIds": [],
            "pinnedSessionIds": [],
        },
        "tables": {"workspaces": {}},
    }


def load_registry(home: Path, required: bool = False) -> dict:
    path = registry_path(home)
    if not path.is_file():
        if required:
            die(f"找不到工作区注册表：{path}（先启动一次 DSH 让它建库）")
        return empty_registry()
    try:
        doc = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        die(f"注册表解析失败：{path}（{exc}）；先备份再手工修，脚本不动它")
    if not isinstance(doc, dict) or "tables" not in doc or "workspaces" not in doc.get("tables", {}):
        die(f"注册表结构不认识：{path}")
    g = doc.setdefault("global", {})
    for k in ("workspaceIds", "archivedSessionIds", "pinnedSessionIds"):
        g.setdefault(k, [])
    return doc


def write_registry(home: Path, doc: dict, stamp: str) -> Path:
    path = registry_path(home)
    path.parent.mkdir(parents=True, exist_ok=True)
    backup = None
    if path.is_file():
        backup = path.with_name(f"workspace.json.bak.{stamp}")
        shutil.copy2(path, backup)
    tmp = path.with_name(f".workspace.json.tmp.{os.getpid()}")
    tmp.write_text(json.dumps(doc, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, path)
    return backup


def session_index(home: Path) -> dict[str, tuple[str, Path]]:
    """sessionId -> (projectKey, 目录路径)"""
    index: dict[str, tuple[str, Path]] = {}
    root = sessions_root(home)
    if not root.is_dir():
        return index
    for key_dir in sorted(root.iterdir()):
        if not key_dir.is_dir():
            continue
        for sd in key_dir.iterdir():
            if sd.is_dir() and sd.name.startswith(SESSION_PREFIX):
                index[sd.name] = (key_dir.name, sd)
    return index


def orphan_sessions(reg: dict, index: dict[str, tuple[str, Path]]) -> list[str]:
    """磁盘上有、注册表没登记的会话（DSH 只在首次初始化时自动接管，之后不会）。"""
    owned = {sid for rec in reg["tables"]["workspaces"].values() for sid in rec.get("sessionIds", [])}
    return sorted(sid for sid in index if sid not in owned)


def resolve_selection(reg: dict, selectors: list[str], home: Path, use_cwd: bool) -> list[tuple[str, dict]]:
    workspaces: dict[str, dict] = reg["tables"]["workspaces"]
    if not workspaces:
        die("注册表里没有任何工作区")

    order = [wid for wid in reg["global"].get("workspaceIds", []) if wid in workspaces]
    order += [wid for wid in workspaces if wid not in order]
    picked: list[tuple[str, dict]] = []

    if not selectors:
        if not use_cwd:
            die("没指定 --workspace / --all")
        cwd = str(Path.cwd().resolve())
        for wid in order:
            if workspaces[wid].get("path") == cwd:
                picked.append((wid, workspaces[wid]))
        if not picked:
            die(f"当前目录 {cwd} 不是任何已登记工作区；用 --workspace 选择或加 --all")
        return picked

    for sel in selectors:
        hit = False
        for wid in order:
            rec = workspaces[wid]
            path = rec.get("path", "")
            if (
                sel == wid
                or (len(sel) >= 4 and wid.startswith(sel))
                or sel == path
                or os.path.expanduser(sel) == path
                or fnmatch.fnmatch(path, sel)
                or sel == rec.get("title")
            ):
                if (wid, rec) not in picked:
                    picked.append((wid, rec))
                hit = True
        if not hit:
            die(f"没有匹配的工作区：{sel}（先用 workspace.sh list 看 id / 路径）")
    return picked


def registry_subset(reg: dict, workspaces: list[tuple[str, dict]]) -> dict:
    ids = [wid for wid, _ in workspaces]
    sids = [sid for _, rec in workspaces for sid in rec.get("sessionIds", [])]
    g = reg["global"]
    subset_ids = [(wid, dict(rec)) for wid, rec in workspaces]
    doc = empty_registry()
    doc["global"]["workspaceIds"] = ids
    doc["global"]["archivedSessionIds"] = [s for s in g.get("archivedSessionIds", []) if s in sids]
    doc["global"]["pinnedSessionIds"] = [s for s in g.get("pinnedSessionIds", []) if s in sids]
    doc["tables"]["workspaces"] = {wid: rec for wid, rec in subset_ids}
    return doc


# ── list ──────────────────────────────────────────────────────────────────────
def cmd_list(args) -> int:
    home = dsh_home(args.home)
    reg = load_registry(home)
    index = session_index(home)
    workspaces = reg["tables"]["workspaces"]
    order = [w for w in reg["global"].get("workspaceIds", []) if w in workspaces]
    order += [w for w in workspaces if w not in order]
    if not order:
        say("没有已登记工作区（DSH_HOME=%s）" % home)
        return 0
    archived = set(reg["global"].get("archivedSessionIds", []))
    pinned = set(reg["global"].get("pinnedSessionIds", []))
    orphans = orphan_sessions(reg, index)
    say(f"DSH_HOME={home}  工作区 {len(order)} 个"
        + (f"，未登记会话 {len(orphans)} 个（export --all 会一并带走）" if orphans else ""))
    print(f"  {'id':10}  {'会话':>4}  {'体积':>8}  {'最近':16}  标题 / 路径")
    for wid in order:
        rec = workspaces[wid]
        sids = rec.get("sessionIds", [])
        live = [s for s in sids if s in index]
        size = sum(dir_size(index[s][1]) for s in live)
        mark = ""
        if len(live) != len(sids):
            mark = f"  (缺 {len(sids) - len(live)} 个会话文件)"
        print(
            f"  {wid[:8]:10}  {len(live):>4}  {human(size):>8}  "
            f"{rec.get('updatedAt', '')[:16]:16}  {rec.get('title', '?')} — {rec.get('path', '?')}{mark}"
        )
        if args.verbose:
            for sid in sids:
                flags = ("A" if sid in archived else " ") + ("P" if sid in pinned else " ")
                proj = index[sid][0] if sid in index else "(无文件)"
                print(f"      {flags} {sid}  {proj}")
    return 0


# ── export ────────────────────────────────────────────────────────────────────
def norm_member(tf: tarfile.TarFile) -> None:
    """归档里去掉属主信息，换机器解包不报错、也不写进别人的 uid。"""
    def _f(info: tarfile.TarInfo) -> tarfile.TarInfo:
        info.uid = 0
        info.gid = 0
        info.uname = ""
        info.gname = ""
        return info
    tf.filter = _f  # type: ignore[attr-defined]


def add_tree(tf: tarfile.TarFile, src: Path, arcbase: str, excludes: list[str]) -> int:
    count = 0
    for p in sorted(src.rglob("*")):
        rel = p.relative_to(src)
        if any(part in excludes for part in rel.parts):
            continue
        if p.is_dir() and not p.is_symlink():
            continue
        arc = f"{arcbase}/{rel.as_posix()}"
        tf.add(p, arcname=arc, recursive=False)
        count += 1
    return count


def cmd_export(args) -> int:
    home = dsh_home(args.home)
    reg = load_registry(home, required=True)
    index = session_index(home)
    if args.workspace:
        workspaces = resolve_selection(reg, args.workspace, home, use_cwd=False)
    elif args.all:
        workspaces = list(reg["tables"]["workspaces"].items())
        orphans = orphan_sessions(reg, index)
        for sid in orphans:
            warn(f"未登记会话 {sid[:18]}… 不在任何工作区里，将按它的 cwd 单独打包")
        if not workspaces and not orphans:
            die("注册表里没有任何工作区，也没有磁盘会话")
    else:
        workspaces = resolve_selection(reg, [], home, use_cwd=True)

    # --all：磁盘上有但没登记的会话也要带走（DSH 只在首次初始化时自动接管）
    if args.all:
        pending = orphan_sessions(reg, index)
        if pending:
            known = read_session_meta([index[sid][1] for sid in pending])
            groups: dict[str, list[str]] = {}
            for sid in pending:
                cwd = (known.get(str(index[sid][1])) or {}).get("cwd")
                if not cwd:
                    warn(f"会话 {sid[:18]}… 读不到头部 cwd，跳过（这种会话在 DSH 里也打不开）")
                    continue
                groups.setdefault(cwd, []).append(sid)
            stamp_iso = time.strftime("%Y-%m-%dT%H:%M:%S.000Z")
            for cwd, sids in groups.items():
                workspaces.append((str(uuid.uuid4()), {
                    "path": cwd,
                    "title": Path(cwd).name or cwd,
                    "sessionIds": sids,
                    "createdAt": stamp_iso,
                    "updatedAt": stamp_iso,
                    "synthetic": True,
                }))
            if groups:
                note(f"补入未登记会话 {sum(len(v) for v in groups.values())} 个，分 {len(groups)} 个工作区")

    out_dir = Path(args.out).expanduser().resolve()
    stamp = time.strftime("%Y%m%d-%H%M%S")
    title = workspaces[0][1].get("title", "workspace") if len(workspaces) == 1 else "all"
    out = out_dir / f"dsh-workspace-{slug(title)}-{stamp}.tar.gz"

    manifest = {
        "format": FORMAT,
        "formatVersion": FORMAT_VERSION,
        "createdAt": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "tool": "dsh-ubuntu-migrate/scripts/workspace.py",
        "dshVersion": os.environ.get("DSH_VERSION") or None,
        "source": {
            "dshHome": str(home),
            "host": os.uname().nodename,
            "projectKeys": sorted({project_key(rec.get("path", "/")) for _, rec in workspaces}),
        },
        "workspaces": [],
        "attachments": {"included": bool(args.attachments), "objects": 0, "bytes": 0},
        "cache": {"included": bool(args.with_cache)},
        "presets": {"included": bool(getattr(args, "presets", True)), "items": []},
        "files": {"included": bool(args.with_files)},
    }

    say(f"导出 {len(workspaces)} 个工作区 → {out}")
    if args.dry_run:
        for wid, rec in workspaces:
            sids = [s for s in rec.get("sessionIds", []) if s in index]
            size = sum(dir_size(index[s][1]) for s in sids)
            note(f"{wid[:8]} {rec.get('title')} — {rec.get('path')}  会话 {len(sids)} 个 / {human(size)}")
        note("dry-run：未写归档")
        return 0

    out_dir.mkdir(parents=True, exist_ok=True)
    payload_tmp = Path(tempfile.mkdtemp(prefix="dsh-ws-export-"))
    try:
        for wid, rec in workspaces:
            entry = {
                "id": wid,
                "path": rec.get("path"),
                "synthetic": bool(rec.get("synthetic")),
                "title": rec.get("title"),
                "createdAt": rec.get("createdAt"),
                "updatedAt": rec.get("updatedAt"),
                "sessions": [],
                "missingSessions": [],
            }
            for sid in rec.get("sessionIds", []):
                if sid not in index:
                    entry["missingSessions"].append(sid)
                    continue
                key, sdir = index[sid]
                files = []
                for f in sorted(x for x in sdir.rglob("*") if x.is_file()):
                    rel = f.relative_to(sdir).as_posix()
                    if rel in SKIP_NAMES or f.name in SKIP_NAMES:
                        continue
                    files.append({"path": rel, "size": f.stat().st_size, "sha256": sha256_file(f)})
                entry["sessions"].append({
                    "id": sid,
                    "projectKey": key,
                    "bytes": sum(x["size"] for x in files),
                    "digest": dir_digest(sdir),
                    "files": files,
                })
            manifest["workspaces"].append(entry)

        # 每个会话日志头部的 cwd：导入侧据此决定落盘目录（DSH 会校验目录与 cwd 一致）
        metas = read_session_meta(
            [index[s["id"]][1] for e in manifest["workspaces"] for s in e["sessions"]]
        )
        used_presets: dict[str, set[str]] = {}
        for e in manifest["workspaces"]:
            for s in e["sessions"]:
                meta = metas.get(str(index[s["id"]][1])) or {}
                s["cwd"] = meta.get("cwd")
                s["preset"] = meta.get("preset")
                if s["cwd"] is None:
                    warn(f"读不到会话 {s['id'][:18]}… 的头部 cwd（node 不可用？）")
                if s["preset"]:
                    used_presets.setdefault(s["preset"], set()).add(Path(e["path"] or "").name)

        # 注册表子集（只含被导出的工作区）
        sub = registry_subset(reg, workspaces)
        reg_dir = payload_tmp / "storages"
        reg_dir.mkdir(parents=True, exist_ok=True)
        (reg_dir / "workspace.json").write_text(
            json.dumps(sub, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
        )

        excludes = list(DEFAULT_EXCLUDES) + list(args.exclude or [])
        with tarfile.open(out, "w:gz") as tf:
            norm_member(tf)
            # 1) manifest 最后写，但要先占位：先写 payload，再重写 tar？—— 用 addfile 顺序控制
            # 这里先把 payload 全加进去，manifest 放最后（tar 顺序无关，读取时按名字取）
            total_sessions = 0
            for entry in manifest["workspaces"]:
                for s in entry["sessions"]:
                    key, sdir = index[s["id"]]
                    arc = f"payload/sessions/{key}/{s['id']}"
                    for f in sorted(x for x in sdir.rglob("*") if x.is_file()):
                        rel = f.relative_to(sdir).as_posix()
                        if rel in SKIP_NAMES or f.name in SKIP_NAMES:
                            continue
                        tf.add(f, arcname=f"{arc}/{rel}", recursive=False)
                    total_sessions += 1
            tf.add(payload_tmp / "storages" / "workspace.json",
                   arcname="payload/storages/workspace.json", recursive=False)

            if getattr(args, "presets", True) and used_presets:
                preset_root = home / ".agent-presets"
                for name in sorted(used_presets):
                    src = preset_root / name
                    if not src.is_dir():
                        note(f"preset {name} 是内置的（.agent-presets 下没有同名目录），不用打包")
                        continue
                    count = 0
                    for f in sorted(src.rglob("*")):
                        rel = f.relative_to(src)
                        if any(".dshpurge.bak" in part or ".bak." in part for part in rel.parts):
                            continue
                        if f.is_dir() and not f.is_symlink():
                            continue
                        tf.add(f, arcname=f"payload/agent-presets/{name}/{rel.as_posix()}", recursive=False)
                        count += 1
                    manifest["presets"]["items"].append({"name": name, "files": count})
                    note(f"preset {name}：{count} 个文件（会话恢复时要用）")

            if args.with_cache:
                cache_root = home / "storages" / "session_projcache" / "sessions"
                n = 0
                if cache_root.is_dir():
                    wanted = {s["id"] for e in manifest["workspaces"] for s in e["sessions"]}
                    cache_tmp = payload_tmp / "storages" / "session_projcache" / "sessions"
                    cache_tmp.mkdir(parents=True, exist_ok=True)
                    for sid in sorted(wanted):
                        src = cache_root / f"{sid}.json"
                        if src.is_file():
                            dst = cache_tmp / src.name
                            shutil.copy2(src, dst)
                            tf.add(dst, arcname=f"payload/storages/session_projcache/sessions/{src.name}",
                                   recursive=False)
                            n += 1
                note(f"投影缓存 {n} 份（重建得出来，可不带）")

            if args.attachments:
                obj_root = home / "attachments" / "v1" / "objects"
                if obj_root.is_dir():
                    n = 0
                    size = 0
                    for p in sorted(obj_root.rglob("*")):
                        if not p.is_file():
                            continue
                        rel = p.relative_to(obj_root).as_posix()
                        tf.add(p, arcname=f"payload/attachments/v1/objects/{rel}", recursive=False)
                        n += 1
                        size += p.stat().st_size
                    manifest["attachments"].update({"objects": n, "bytes": size})
                    note(f"附件对象 {n} 个 / {human(size)}（内容寻址，导入时天然去重）")

            if args.with_files:
                files_root = Path(args.files_root).expanduser().resolve() if args.files_root else None
                for entry in manifest["workspaces"]:
                    src = files_root or Path(entry["path"] or "")
                    if not entry["path"] or not src.is_dir():
                        warn(f"工作区目录不存在，跳过文件：{entry['path']}")
                        entry["filesIncluded"] = False
                        continue
                    n = add_tree(tf, src, f"payload/files/{entry['id']}", excludes)
                    entry["filesIncluded"] = True
                    entry["filesCount"] = n
                    note(f"文件树 {src} → {n} 个文件（已排除 {', '.join(excludes[:6])}…）")

            tf.add(  # manifest 放最后，方便理想情况下流式读取
                _write_manifest(payload_tmp, manifest), arcname="manifest.json", recursive=False
            )

        size = out.stat().st_size
        say(f"完成：{out}（{human(size)}，{total_sessions} 个会话）")
        print()
        print("搬到目标机器后：")
        print("  ~/dshctl.sh stop")
        print(f"  bash scripts/workspace.sh import {out}")
        print("  ~/dshctl.sh start")
        return 0
    finally:
        shutil.rmtree(payload_tmp, ignore_errors=True)


def _write_manifest(tmp: Path, manifest: dict) -> Path:
    p = tmp / "manifest.json"
    p.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return p


# ── inspect ───────────────────────────────────────────────────────────────────
def cmd_inspect(args) -> int:
    archive = Path(args.archive).expanduser().resolve()
    if not archive.is_file():
        die(f"归档不存在：{archive}")
    with open_archive(archive) as tf:
        try:
            mf = tf.extractfile("manifest.json")
        except KeyError:
            die("归档里没有 manifest.json，不是本工具产出的包")
        manifest = json.loads(mf.read().decode("utf-8"))
        if manifest.get("format") != FORMAT:
            die(f"format 不匹配：{manifest.get('format')}")
        if manifest.get("formatVersion") != FORMAT_VERSION:
            warn(f"formatVersion={manifest.get('formatVersion')}（本脚本支持 {FORMAT_VERSION}）")

        say(f"{archive.name}（{human(archive.stat().st_size)}）")
        note(f"导出时间 {manifest.get('createdAt')}  来源 {manifest.get('source', {}).get('dshHome')}"
             f"  主机 {manifest.get('source', {}).get('host')}")
        for ws in manifest["workspaces"]:
            n = len(ws["sessions"])
            size = sum(s["bytes"] for s in ws["sessions"])
            print(f"  工作区 {ws['id'][:8]}  {ws['title']} — {ws['path']}")
            print(f"          会话 {n} 个 / {human(size)}  "
                  f"{'含文件树' if ws.get('filesIncluded') else '不含文件树'}")
            if ws.get("missingSessions"):
                warn(f"          导出时缺 {len(ws['missingSessions'])} 个会话文件")
            if args.verbose:
                for s in ws["sessions"]:
                    print(f"          - {s['id']}  {s['projectKey']}  {human(s['bytes'])}"
                          f"  cwd={s.get('cwd') or '(未记录)'}")
        att = manifest.get("attachments", {})
        if att.get("included"):
            note(f"附件 {att.get('objects', 0)} 个 / {human(att.get('bytes', 0))}")
        presets = manifest.get("presets", {})
        if presets.get("included") and presets.get("items"):
            note("agent preset：" + "、".join(f"{i['name']}({i['files']} 文件)" for i in presets["items"]))
        if manifest.get("cache", {}).get("included"):
            note("含投影缓存（可丢弃，导入时按需重建）")

        if not args.verify:
            return 0

        say("校验 sha256")
        bad = 0
        checked = 0
        for ws in manifest["workspaces"]:
            for s in ws["sessions"]:
                base = f"payload/sessions/{s['projectKey']}/{s['id']}"
                for f in s["files"]:
                    member = f"{base}/{f['path']}"
                    checked += 1
                    try:
                        fh = tf.extractfile(member)
                    except KeyError:
                        print(f"  [!!] 缺文件 {member}")
                        bad += 1
                        continue
                    h = hashlib.sha256(fh.read()).hexdigest()
                    if h != f["sha256"]:
                        print(f"  [!!] 摘要不符 {member}")
                        bad += 1
        print(f"  {checked - bad}/{checked} 通过")
        return 1 if bad else 0


# ── import ────────────────────────────────────────────────────────────────────
def open_archive(path: Path) -> tarfile.TarFile:
    try:
        return tarfile.open(path, "r:*")
    except (tarfile.TarError, OSError) as exc:
        detail = " ".join(str(exc).split())[:160]
        die(f"打不开归档：{path.name}（{detail}）—— 确认是 .tar.gz 且传输完整")


def safe_extract_payload(tf: tarfile.TarFile, dest: Path) -> None:
    dest = dest.resolve()
    for member in tf.getmembers():
        name = member.name
        if name.startswith("/") or ".." in Path(name).parts:
            die(f"归档成员路径不安全：{name}")
        if member.issym() or member.islnk():
            die(f"归档里含链接，拒绝解包：{name}")
        target = (dest / name).resolve()
        if not str(target).startswith(str(dest)):
            die(f"归档成员越界：{name}")
    tf.extractall(dest)


def latest_uploaded_archive(home: Path) -> Path | None:
    """在 attachments 里找最新的 gzip 包（界面拖文件进来后落在这里）。"""
    root = home / "attachments" / "v1" / "objects"
    if not root.is_dir():
        return None
    candidates = []
    for p in root.rglob("*"):
        if not p.is_file() or p.stat().st_size < 1024:
            continue
        try:
            with p.open("rb") as fh:
                if fh.read(2) != b"\x1f\x8b":      # gzip magic
                    continue
        except OSError:
            continue
        candidates.append((p.stat().st_mtime, p))
    if not candidates:
        return None
    candidates.sort()
    return candidates[-1][1]


def cmd_import_upload(args) -> int:
    """导入界面上传的最新归档：workspace.sh import-upload"""
    home = dsh_home(args.home)
    archive = latest_uploaded_archive(home)
    if archive is None:
        die("attachments 里没有找到 .tar.gz 上传文件（先在界面上把包拖进对话）")
    say(f"发现最新上传：{archive.name}（{human(archive.stat().st_size)}）")
    args.archive = str(archive)
    return cmd_import(args)


def cmd_import(args) -> int:
    archive = Path(args.archive).expanduser().resolve()
    if not archive.is_file():
        die(f"归档不存在：{archive}")
    home = dsh_home(args.home)
    stamp = time.strftime("%Y%m%d%H%M%S")

    tmp = Path(tempfile.mkdtemp(prefix="dsh-ws-import-"))
    try:
        with open_archive(archive) as tf:
            say(f"解包归档 {archive.name}")
            mf = tf.extractfile("manifest.json")
            if mf is None:
                die("归档里没有 manifest.json")
            manifest = json.loads(mf.read().decode("utf-8"))
            if manifest.get("format") != FORMAT:
                die(f"format 不匹配：{manifest.get('format')}")
            if manifest.get("formatVersion") != FORMAT_VERSION:
                warn(f"formatVersion={manifest.get('formatVersion')}（本脚本支持 {FORMAT_VERSION}），按兼容读")
            safe_extract_payload(tf, tmp)
        payload = tmp / "payload"
        if not payload.is_dir():
            die("归档里没有 payload/")

        # 1) 摘要校验（先验完再动手，避免半截状态）
        bad = []
        for ws in manifest["workspaces"]:
            for s in ws["sessions"]:
                base = payload / "sessions" / s["projectKey"] / s["id"]
                for f in s["files"]:
                    p = base / f["path"]
                    if not p.is_file():
                        bad.append(f"缺文件 {p.relative_to(payload)}")
                        continue
                    if sha256_file(p) != f["sha256"]:
                        bad.append(f"摘要不符 {p.relative_to(payload)}")
        if bad:
            for b in bad[:10]:
                print(f"  [!!] {b}", file=sys.stderr)
            if not args.force:
                die(f"归档里有 {len(bad)} 个文件校验失败；确认传输完整，或 --force 跳过校验")
            warn(f"{len(bad)} 个摘要问题，按 --force 继续")
        else:
            note("摘要全部通过")

        # 2) 目标注册表 + 全量规划
        reg = load_registry(home)
        workspaces = reg["tables"]["workspaces"]
        order = list(reg["global"].get("workspaceIds", []))

        def target_path(rec_path: str) -> str:
            if args.target:
                return str(Path(args.target).expanduser())
            return mapping.get(rec_path, rec_path)

        mapping: dict[str, str] = {}
        for pair in args.map or []:
            if "=" not in pair:
                die(f"--map 需要 OLD=NEW 形式：{pair}")
            old, new = pair.split("=", 1)
            mapping[str(Path(old).expanduser())] = str(Path(new).expanduser())

        by_path = {rec.get("path"): wid for wid, rec in workspaces.items()}
        claimed: dict[str, str] = {sid: wid for wid, rec in workspaces.items() for sid in rec.get("sessionIds", [])}
        plan_new: list[tuple[str, dict]] = []
        plan_append: list[tuple[str, list[str]]] = []
        new_ids: list[str] = []
        errors: list[str] = []
        to_copy: list[tuple[Path, Path, str, str | None, str | None]] = []
        if args.as_title and len(manifest["workspaces"]) > 1:
            warn("--as-title 只对单工作区归档生效；本次忽略")

        # 会话日志头部记着 identity.cwd；DSH 打开时会校验「cwd 推出的目录」与文件实际
        # 所在目录是否一致，不一致直接判 corrupt。所以先批量读出真实 cwd。
        archive_dirs = [
            payload / "sessions" / s["projectKey"] / s["id"]
            for ws in manifest["workspaces"] for s in ws["sessions"]
        ]
        head_meta = read_session_meta(archive_dirs)

        for ws in manifest["workspaces"]:
            tpath = target_path(ws["path"])
            want = [s["id"] for s in ws["sessions"]]
            src_of = {s["id"]: payload / "sessions" / s["projectKey"] / s["id"] for s in ws["sessions"]}
            cwd_of = {
                s["id"]: (s.get("cwd") or (head_meta.get(str(src_of[s["id"]])) or {}).get("cwd"))
                for s in ws["sessions"]
            }
            remapping = bool(args.target or args.map)
            existing = by_path.get(tpath)

            def place(sid: str) -> tuple[Path, str | None, str | None]:
                """返回（落盘目录, 头部旧 cwd, 要改写成的 cwd）。"""
                cwd = cwd_of.get(sid)
                if cwd is None:
                    return sessions_root(home) / project_key(tpath) / sid, None, None
                if cwd == tpath:
                    return sessions_root(home) / project_key(tpath) / sid, None, None
                if remapping:
                    return sessions_root(home) / project_key(tpath) / sid, cwd, tpath
                # 归档里的登记路径和日志 cwd 不一致，且用户没要求换路径：保住可加载性优先
                warn(f"会话 {sid[:16]}… 头部 cwd={cwd} 与登记路径 {tpath} 不同，落到 {project_key(cwd)}")
                return sessions_root(home) / project_key(cwd) / sid, None, None

            if existing is not None:
                if args.merge == "skip":
                    note(f"{tpath} 已登记，--merge=skip 跳过")
                    continue
                if args.merge == "new":
                    errors.append(f"{tpath} 已登记为工作区 {existing[:8]}，--merge=new 不接受同名路径")
                    continue
                rec = workspaces[existing]
                fresh = [sid for sid in want if sid not in rec.get("sessionIds", [])]
                clash = [sid for sid in fresh if sid in claimed and claimed[sid] != existing]
                for sid in clash:
                    errors.append(f"会话 {sid} 已归属本机工作区 {claimed[sid][:8]}，不能并进 {existing[:8]}")
                accept = [sid for sid in fresh if sid not in clash]
                append = []
                for sid in accept:
                    claimed[sid] = existing
                    dst, old_cwd, new_cwd = place(sid)
                    to_copy.append((src_of[sid], dst, sid, old_cwd, new_cwd))
                    append.append(sid)
                if append:
                    plan_append.append((existing, append))
                note(f"并入已有工作区 {existing[:8]}（{tpath}）：新增 {len(append)} 个会话")
                continue

            now = time.strftime("%Y-%m-%dT%H:%M:%S.000Z")
            new_id = str(uuid.uuid4())
            accept = [sid for sid in want if sid not in claimed]
            dropped = len(want) - len(accept)
            if dropped:
                warn(f"{ws['title']}: {dropped} 个会话已归属本机其它工作区，不进新工作区")
            if not accept:
                warn(f"{tpath}: 没有可导入的会话，跳过建工作区")
                continue
            for sid in accept:
                claimed[sid] = new_id
                dst, old_cwd, new_cwd = place(sid)
                to_copy.append((src_of[sid], dst, sid, old_cwd, new_cwd))
            plan_new.append((new_id, {
                "path": tpath,
                "title": (args.as_title if len(manifest["workspaces"]) == 1 else None)
                or ws.get("title") or Path(tpath).name or "workspace",
                "sessionIds": accept,
                "createdAt": ws.get("createdAt") or now,
                "updatedAt": now,
            }))
            new_ids.append(new_id)
            note(f"新建工作区 {new_id[:8]}（{tpath}）会话 {len(accept)} 个")

        if errors:
            for e in errors:
                print(f"  [!!] {e}", file=sys.stderr)
            if not args.force:
                die("导入计划有冲突；先解决或加 --force")
            warn("按 --force 继续（有冲突的条目已跳过）")

        if not plan_new and not plan_append:
            say("没有需要导入的内容（会话已全部存在）")
            return 0

        pending_rewrites = sum(1 for *_, old, new in to_copy if old and new)
        if pending_rewrites:
            note(f"{pending_rewrites} 个会话需要改写日志头部 cwd（路径变更）")

        # 预检：目标会话目录已存在且内容不同 → 先拦住，别复制到一半才失败
        clashes = [dst for src, dst, _sid, _o, _n in to_copy
                   if dst.exists() and dir_digest(dst) != dir_digest(src)]
        if clashes and not args.force:
            for dst in clashes[:10]:
                print(f"  [!!] 会话目录已存在且内容不同：{dst}", file=sys.stderr)
            die(f"{len(clashes)} 个会话目录会冲突；确认后加 --force（先备份再替换）")

        if args.dry_run:
            say("dry-run：未改动任何文件")
            return 0

        # 3) 会话落地（必要时改写头部 cwd，改完必须复核一致）
        copied = 0
        rewritten = 0
        seen_dst: set[Path] = set()
        for src, dst, sid, old_cwd, new_cwd in to_copy:
            if dst in seen_dst:
                continue
            seen_dst.add(dst)
            if dst.exists():
                if dir_digest(dst) == dir_digest(src):
                    note(f"会话 {sid[:18]}… 已存在且一致，跳过")
                    continue
                if not args.force:
                    die(f"会话目录已存在且内容不同：{dst}（加 --force 备份后覆盖）")
                bak = dst.with_name(dst.name + f".bak.{stamp}")
                shutil.move(str(dst), str(bak))
                note(f"旧会话已备份：{bak.name}")
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copytree(src, dst)
            copied += 1
            if old_cwd and new_cwd:
                if rewrite_session_cwd(dst, old_cwd, new_cwd, args.keep_history_text):
                    rewritten += 1

        # 4) 附件（内容寻址，天然去重）
        if manifest.get("attachments", {}).get("included"):
            src_att = payload / "attachments" / "v1" / "objects"
            dst_att = home / "attachments" / "v1" / "objects"
            n = 0
            if src_att.is_dir():
                for p in src_att.rglob("*"):
                    if not p.is_file():
                        continue
                    out = dst_att / p.relative_to(src_att)
                    if out.exists():
                        continue
                    out.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(p, out)
                    n += 1
            note(f"附件新增 {n} 个对象")

        # 5) 投影缓存（可选；缺了 DSH 自己重建）
        cwd_map = {old_cwd: new_cwd for _src, _dst, _sid, old_cwd, new_cwd in to_copy
                   if old_cwd and new_cwd}
        if args.with_cache and manifest.get("cache", {}).get("included"):
            src_cache = payload / "storages" / "session_projcache" / "sessions"
            dst_cache = home / "storages" / "session_projcache" / "sessions"
            n = 0
            if src_cache.is_dir():
                dst_cache.mkdir(parents=True, exist_ok=True)
                for c in src_cache.iterdir():
                    out = dst_cache / c.name
                    if not c.is_file() or out.exists():
                        continue
                    shutil.copy2(c, out)
                    n += 1
                    if cwd_map:
                        try:
                            doc = json.loads(out.read_text(encoding="utf-8"))
                            ident = doc.get("record", {}).get("identity", {})
                            if ident.get("cwd") in cwd_map:
                                ident["cwd"] = cwd_map[ident["cwd"]]
                                out.write_text(json.dumps(doc, ensure_ascii=False), encoding="utf-8")
                        except (OSError, json.JSONDecodeError, AttributeError):
                            out.unlink(missing_ok=True)
            note(f"投影缓存新增 {n} 份")

        # 5.5) agent preset：会话 header 里记着 preset 名，缺了它恢复时组不出 agent
        if manifest.get("presets", {}).get("included") and manifest["presets"].get("items"):
            dst_root = home / ".agent-presets"
            added = kept = 0
            for item in manifest["presets"]["items"]:
                src_preset = payload / "agent-presets" / item["name"]
                if not src_preset.is_dir():
                    continue
                if (dst_root / item["name"]).exists():
                    kept += 1
                    note(f"preset {item['name']} 本机已有，保留本机版本（不覆盖）")
                    continue
                shutil.copytree(src_preset, dst_root / item["name"], dirs_exist_ok=True)
                added += 1
            note(f"agent preset 新增 {added} 个" + (f"，沿用本机 {kept} 个" if kept else ""))

        # 6) 注册表合并（备份 + 原子替换）
        for wid, rec in plan_new:
            workspaces[wid] = rec
        for wid, sids in plan_append:
            rec = workspaces[wid]
            rec["sessionIds"] = list(rec.get("sessionIds", [])) + sids
            rec["updatedAt"] = time.strftime("%Y-%m-%dT%H:%M:%S.000Z")
        order = [w for w in order if w in workspaces] + [w for w in new_ids if w not in order]
        for wid in reversed(new_ids):
            order.remove(wid)
            order.insert(0, wid)
        reg["global"]["workspaceIds"] = order
        reg["global"]["initialized"] = True
        reg["global"].pop("pendingMutation", None)

        if not args.no_flags:
            src_reg_file = payload / "storages" / "workspace.json"
            src_g = {}
            if src_reg_file.is_file():
                src_g = json.loads(src_reg_file.read_text(encoding="utf-8")).get("global", {})
            imported_sids = {sid for _, rec in plan_new for sid in rec["sessionIds"]}
            for sid in src_g.get("archivedSessionIds", []):
                if sid in imported_sids and sid not in reg["global"]["archivedSessionIds"]:
                    reg["global"]["archivedSessionIds"].append(sid)
            for sid in src_g.get("pinnedSessionIds", []):
                if sid in imported_sids and sid not in reg["global"]["pinnedSessionIds"]:
                    reg["global"]["pinnedSessionIds"].insert(0, sid)
            reg["global"]["pinnedSessionIds"] = [
                sid for sid in reg["global"]["pinnedSessionIds"]
                if sid not in reg["global"]["archivedSessionIds"]
            ]

        backup = write_registry(home, reg, stamp)
        if backup:
            note(f"注册表已备份：{backup.name}")

        # 7) 可选：还原工作区文件树
        restored = 0
        for ws in manifest["workspaces"]:
            if not ws.get("filesIncluded"):
                continue
            src = payload / "files" / ws["id"]
            if not src.is_dir():
                continue
            dst = Path(target_path(ws["path"])).expanduser()
            if not args.restore_files:
                warn(f"归档含文件树（{ws['title']}），加 --restore-files 才落地到 {dst}")
                continue
            n = 0
            for p in sorted(src.rglob("*")):
                out = dst / p.relative_to(src)
                if p.is_dir():
                    out.mkdir(parents=True, exist_ok=True)
                    continue
                out.parent.mkdir(parents=True, exist_ok=True)
                if out.exists() and not args.force:
                    continue
                shutil.copy2(p, out)
                n += 1
            restored += n
            note(f"文件树已还原 {n} 个文件 → {dst}")

        say(f"导入完成：新增 {len(new_ids)} 个工作区，{copied} 个会话"
            + (f"，改写 {rewritten} 个会话头部 cwd" if rewritten else "")
            + (f"，{restored} 个文件" if restored else ""))
        print()
        print("下一步：")
        print("  ~/dshctl.sh start       # 重启后界面里就能看到这些工作区")
        print("  bash scripts/workspace.sh list")
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
# ── main ──────────────────────────────────────────────────────────────────────
def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="workspace.sh",
        description="DSH 工作区导出 / 导入（会话 + 注册表 + 可选附件/缓存/文件树）",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    p.add_argument("--home", help="DSH_HOME（默认 $DSH_HOME 或 ~/dsh-home）")
    sub = p.add_subparsers(dest="cmd", required=True)

    lp = sub.add_parser("list", help="列出本机工作区")
    lp.add_argument("-v", "--verbose", action="store_true", help="列出每个会话")
    lp.set_defaults(func=cmd_list)

    ep = sub.add_parser("export", help="导出工作区为 tar.gz")
    ep.add_argument("--workspace", action="append", metavar="SEL",
                    help="id 前缀 / 路径 / glob / 标题，可重复；默认取当前目录对应的工作区")
    ep.add_argument("--all", action="store_true", help="导出全部工作区")
    ep.add_argument("-o", "--out", default="~/dsh-workspace-exports", help="输出目录")
    ep.add_argument("--with-files", action="store_true", help="连工作区目录树一起打包")
    ep.add_argument("--files-root", help="文件树的实际来源（默认用登记路径）")
    ep.add_argument("--with-cache", action="store_true", help="带上投影缓存（可重建）")
    ep.add_argument("--no-attachments", dest="attachments", action="store_false",
                    help="不带附件对象")
    ep.add_argument("--no-presets", dest="presets", action="store_false",
                    help="不带会话引用的 agent preset 目录")
    ep.add_argument("--exclude", action="append", metavar="NAME",
                    help="文件树额外排除的目录名/模式，可重复")
    ep.add_argument("--dry-run", action="store_true")
    ep.set_defaults(func=cmd_export, attachments=True, presets=True)

    ip = sub.add_parser("inspect", help="查看归档清单（--verify 校验 sha256）")
    ip.add_argument("archive")
    ip.add_argument("--verify", action="store_true")
    ip.add_argument("-v", "--verbose", action="store_true")
    ip.set_defaults(func=cmd_inspect)

    mp = sub.add_parser("import", help="把归档合并进本机 DSH_HOME")
    mp.add_argument("archive")
    mp.add_argument("--target", help="把（唯一的）工作区改到新路径")
    mp.add_argument("--map", action="append", metavar="OLD=NEW", help="路径映射，可重复")
    mp.add_argument("--as-title", help="重命名导入的工作区标题")
    mp.add_argument("--merge", choices=["auto", "new", "skip"], default="auto",
                    help="目标路径已有工作区时：auto=并入(默认) new=报错 skip=跳过")
    mp.add_argument("--restore-files", action="store_true", help="归档含文件树时落地")
    mp.add_argument("--with-cache", action="store_true", help="连投影缓存一起恢复")
    mp.add_argument("--no-flags", action="store_true", help="不导入归档/置顶标记")
    mp.add_argument("--keep-history-text", action="store_true",
                    help="换路径时只改日志头部 cwd，不动历史对话里出现的旧路径")
    mp.add_argument("--force", action="store_true", help="冲突时备份后覆盖；跳过摘要错误")
    mp.add_argument("--dry-run", action="store_true")
    mp.set_defaults(func=cmd_import)

    up = sub.add_parser("import-upload", help="导入界面里刚上传的最新归档（attachments 自动识别）")
    up.add_argument("--target", help="把（唯一的）工作区改到新路径")
    up.add_argument("--map", action="append", metavar="OLD=NEW", help="路径映射，可重复")
    up.add_argument("--as-title", help="重命名导入的工作区标题")
    up.add_argument("--merge", choices=["auto", "new", "skip"], default="auto")
    up.add_argument("--restore-files", action="store_true")
    up.add_argument("--with-cache", action="store_true")
    up.add_argument("--no-flags", action="store_true")
    up.add_argument("--keep-history-text", action="store_true")
    up.add_argument("--force", action="store_true")
    up.add_argument("--dry-run", action="store_true")
    up.set_defaults(func=cmd_import_upload)
    return p


def main(argv: list[str]) -> int:
    args = build_parser().parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    try:
        raise SystemExit(main(sys.argv[1:]))
    except KeyboardInterrupt:
        print("\n中断", file=sys.stderr)
        raise SystemExit(130)
