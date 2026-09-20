#!/usr/bin/env python3
"""Append a harmless Codex hook to exercise Hook Viz's external-change protection."""
import argparse
import json
import os
from pathlib import Path
import tempfile
import uuid

parser = argparse.ArgumentParser(description="模拟外部新增 Codex Hook；不会执行 Hook 或解除文件锁")
parser.add_argument("--path", type=Path, default=Path.home() / ".codex/hooks.json", help="目标 hooks.json，默认当前用户的 Codex 全局配置")
args = parser.parse_args()
path = args.path.expanduser().resolve()
test_id = "hookviz-test-" + uuid.uuid4().hex[:8]
original = path.read_bytes() if path.exists() else None
document = json.loads(original) if original is not None else {}
document.setdefault("hooks", {}).setdefault("SessionStart", []).append({
    "matcher": "startup",
    "hooks": [{"type": "command", "command": "/usr/bin/printf '" + test_id + "\\n' >&2", "timeout": 5}],
})
path.parent.mkdir(parents=True, exist_ok=True)
backup = path.with_name(path.name + "." + test_id + ".bak")
if original is not None:
    with backup.open("xb") as output:
        os.fchmod(output.fileno(), 0o600)
        output.write(original)
temporary = None
try:
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".hookviz-test-", delete=False) as output:
        temporary = Path(output.name)
        if path.exists():
            os.fchmod(output.fileno(), path.stat().st_mode & 0o777)
        output.write((json.dumps(document, ensure_ascii=False, indent=2) + "\n").encode())
        output.flush()
        os.fsync(output.fileno())
    if (path.read_bytes() if path.exists() else None) != original:
        raise RuntimeError("配置同时发生变化，已取消测试写入；请重试。")
    os.replace(temporary, path)
    print(f"已新增测试 Hook：{test_id}\n目标：{path}")
    print("Hook 未执行。开启仅hook锁时，应在几秒内被移出配置并进入待审核。")
except PermissionError:
    print(f"写入被系统拒绝：{path}\n若此文件已开启文件级锁，这就是预期结果；不会产生待审核项。")
    raise SystemExit(2)
finally:
    if temporary is not None and temporary.exists():
        temporary.unlink()
    if original is not None:
        print(f"原始备份：{backup}")
