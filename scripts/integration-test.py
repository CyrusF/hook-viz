#!/usr/bin/env python3
"""Exercise a real launchd agent and XPC using an isolated home, without system notifications."""
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import time
import uuid
import sys
import shlex

repo = Path(__file__).resolve().parent.parent
bin_dir = Path(subprocess.check_output(["swift", "build", "--show-bin-path"], cwd=repo, text=True).strip())
root = Path(tempfile.mkdtemp(prefix="hookviz-integration-"))
name = "dev.hookviz.test." + uuid.uuid4().hex
domain = f"gui/{os.getuid()}"
plist = root / "agent.plist"
config = root / "home/.claude/settings.json"
config.parent.mkdir(parents=True)
config.write_text(json.dumps({"theme": "keep", "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "echo initial"}]}]}}))
plist.write_bytes(plistlib.dumps({"Label": name, "ProgramArguments": [str(bin_dir / "HookAgent"), "--service", name, "--fixture-root", str(root)], "MachServices": {name: True}, "RunAtLoad": True, "KeepAlive": True, "StandardErrorPath": str(root / "stderr.log")}))

def command(*args, check=True):
    return subprocess.run(args, text=True, capture_output=True, check=check, timeout=30)

def request(action, **kwargs):
    result = command(str(bin_dir / "hookctl"), "--service", name, "request", json.dumps({"action": action, **kwargs}), check=False)
    if result.returncode:
        raise AssertionError(result.stdout + result.stderr)
    response = json.loads(result.stdout)
    assert not response.get("error"), response
    return response

def wait(predicate):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        response = request("snapshot")
        if predicate(response):
            return response
        time.sleep(0.2)
    raise AssertionError("Timed out waiting for agent state")

started = False
try:
    command("launchctl", "bootstrap", domain, str(plist))
    started = True
    response = request("snapshot")
    source = next(s for s in response["state"]["sources"] if Path(s["path"]).resolve() == config.resolve())
    # Probe action dispatch on a non-admin fixture without invoking any administrator operation.
    probe = command(str(bin_dir / "hookctl"), "--service", name, "request",
                    json.dumps({"action": "authorizeRepair", "id": source["id"]}), check=False)
    assert probe.returncode == 1 and json.loads(probe.stdout)["error"] == "仅系统级 requirements.toml 支持自动恢复", probe
    request("protectionMode", id=source["id"], mode="review", text=source["lastHash"])
    config.write_text(config.read_text().replace("echo initial", "echo outside"))
    response = wait(lambda r: any(h["status"] == "待审核" for h in r["state"]["hooks"]))
    pending = next(h for h in response["state"]["hooks"] if h["status"] == "待审核")
    assert all(not group["hooks"] for group in json.loads(config.read_text())["hooks"]["Stop"])
    request("protectionMode", id=source["id"], mode="file")
    assert config.stat().st_flags & 2
    request("approve", id=pending["id"])
    assert config.stat().st_flags & 2
    assert "echo outside" in config.read_text()
    request("import", id=source["id"], text=json.dumps({"hooks": {"Stop": [{"hooks": [{"command": "echo staged"}]}]}}))
    assert "echo staged" not in config.read_text()
    command("launchctl", "kickstart", "-k", domain + "/" + name)
    response = wait(lambda r: any(h["status"] == "待审核" and "staged" in h["handler"].get("command", "") for h in r["state"]["hooks"]))
    assert "echo staged" not in config.read_text()
    if "--claude" in sys.argv:
        claude = shutil.which("claude")
        assert claude, "Claude Code must be installed for --claude"
        marker = root / "session-start-marker"
        payload = json.dumps({"hooks": {"SessionStart": [{"hooks": [{"type": "command", "command": "/usr/bin/touch " + shlex.quote(str(marker))}]}]}})
        response = request("import", id=source["id"], text=payload)
        hook = next(h for h in response["state"]["hooks"] if h["event"] == "SessionStart")
        request("approve", id=hook["id"])
        environment = dict(os.environ)
        environment.update(CLAUDE_CONFIG_DIR=str(config.parent), CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1", DISABLE_AUTOUPDATER="1", ANTHROPIC_BASE_URL="http://127.0.0.1:9", ANTHROPIC_API_KEY="hookviz-local-fixture")
        def initialize_claude():
            result = subprocess.run([claude, "--init-only", "--setting-sources", "user", "--no-chrome", "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}'], cwd=root, env=environment, text=True, capture_output=True, timeout=25)
            assert result.returncode == 0, result.stderr[-1500:] + result.stdout[-1500:]
        initialize_claude()
        assert marker.exists(), "Claude did not execute the approved SessionStart fixture"
        marker.unlink()
        request("disable", id=hook["id"])
        initialize_claude()
        assert not marker.exists(), "Claude executed a disabled fixture"
        print("PASS: installed Claude Code --init-only runs approved SessionStart hook and skips disabled hook; no model conversation")
    # Ordinary files must never be rewritten or relocked by an external-change scan.
    os.chflags(config, config.stat().st_flags & ~2)
    config.write_bytes(b"{}")
    request("scan")
    assert config.read_bytes() == b"{}" and not config.stat().st_flags & 2
    request("stopProtection")
    assert not config.stat().st_flags & 2
    print("PASS: launchd + XPC, directory monitoring, quarantine, approval, ordinary files left unchanged, uchg relock after approval, persistent pending state after restart, unlock cleanup")
finally:
    if started:
        command("launchctl", "bootout", domain + "/" + name, check=False)
    # Fixture-only cleanup, even after a failed assertion.
    for path in root.rglob("*"):
        if path.is_file() and path.stat().st_flags & 2:
            os.chflags(path, path.stat().st_flags & ~2)
    if (root / "stderr.log").exists():
        errors = (root / "stderr.log").read_text()
        if errors.strip():
            print(errors[-3000:])
    shutil.rmtree(root)
