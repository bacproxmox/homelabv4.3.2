#!/usr/bin/env python3
import datetime as dt
import hashlib
import html
import json
import os
import re
import shlex
import socket
import subprocess
import threading
import time
import traceback
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

ROOT = Path(os.environ.get("HOMELABV4_ROOT", "/opt/homelabv4"))
AGENT = ROOT / "agent"
STATE = ROOT / "state"
LOGS = ROOT / "logs"
MANIFEST = AGENT / "manifests" / "guided-steps.json"
BRANDING = AGENT / "manifests" / "branding-packs.json"
SCRIPT_CATALOG = AGENT / "manifests" / "script-catalog.json"
OLLAMA_CATALOG = AGENT / "manifests" / "ollama-model-catalog.json"
OLLAMA_LIBRARY_CACHE = STATE / "ollama-library-catalog.json"
PAYLOAD_MANIFEST = AGENT / ".payload-manifest.json"
RUNS_FILE = STATE / "runs.json"
STEPS_FILE = STATE / "steps.json"
SCRIPT_STATES_FILE = STATE / "script-states.json"
INSTALL_PROFILE_FILE = STATE / "install-profile.json"
STABILITY_GATE_FILE = STATE / "stability-gate.json"
VERSION = "4.3.2"
STARTED = time.time()

STATE.mkdir(parents=True, exist_ok=True)
LOGS.mkdir(parents=True, exist_ok=True)

running_processes: dict[str, subprocess.Popen] = {}
active_run_ids: set[str] = set()
lock = threading.Lock()
CORE_DISCOVERY_ROOTS = ("tasks", "vm", "services", "config", "maintenance", "flows", "additionals", "gpu")
PAYLOAD_HASH_EXCLUDE_NAMES = {".payload-manifest.json"}
PAYLOAD_HASH_EXCLUDE_DIRS = {"__pycache__", ".git", "node_modules"}
PAYLOAD_HASH_EXCLUDE_SUFFIXES = {".pyc", ".pyo"}


def now() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat()


def read_json(path: Path, default):
    if not path.exists():
        return default
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return default


def payload_manifest():
    return read_json(PAYLOAD_MANIFEST, {})


def agent_version() -> str:
    manifest = payload_manifest()
    return manifest.get("version", VERSION)


def should_hash_payload_file(path: Path) -> bool:
    if path.name in PAYLOAD_HASH_EXCLUDE_NAMES:
        return False
    if path.suffix in PAYLOAD_HASH_EXCLUDE_SUFFIXES:
        return False
    if any(part in PAYLOAD_HASH_EXCLUDE_DIRS for part in path.parts):
        return False
    return True


def payload_hash():
    digest = hashlib.sha256()
    file_count = 0
    byte_count = 0
    if not AGENT.exists():
        return {"payloadHash": "", "fileCount": 0, "byteCount": 0}
    for path in sorted(item for item in AGENT.rglob("*") if item.is_file() and should_hash_payload_file(item)):
        rel = path.relative_to(AGENT).as_posix()
        digest.update(rel.encode("utf-8"))
        digest.update(b"\0")
        with path.open("rb") as handle:
            while True:
                chunk = handle.read(1024 * 1024)
                if not chunk:
                    break
                byte_count += len(chunk)
                digest.update(chunk)
        digest.update(b"\0")
        file_count += 1
    return {"payloadHash": digest.hexdigest(), "fileCount": file_count, "byteCount": byte_count}


def write_json(path: Path, data) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, indent=2), encoding="utf-8")
    tmp.replace(path)


def guided_steps():
    return read_json(MANIFEST, {"steps": []}).get("steps", [])


def branding_packs():
    return read_json(BRANDING, {"packs": []}).get("packs", [])


def core_roots() -> list[Path]:
    candidates = [ROOT / "core", AGENT / "core", ROOT / "core" / "agent" / "core"]
    seen = set()
    roots = []
    for candidate in candidates:
        marker = candidate / "bin" / "homelab"
        if not marker.exists():
            continue
        resolved = candidate.resolve()
        if resolved in seen:
            continue
        seen.add(resolved)
        roots.append(resolved)
    return roots


def active_core_root() -> Path | None:
    roots = core_roots()
    return roots[0] if roots else None


def title_from_path(path: str) -> str:
    stem = Path(path).stem
    parts = [part for part in stem.replace("_", "-").split("-") if part and not part.isdigit()]
    return " ".join(part.upper() if part.lower() in {"vm", "ai", "pbs", "nfs", "gpu", "smtp"} else part.capitalize() for part in parts)


def core_category(path: str) -> str:
    parts = path.split("/")
    joined = path.lower()
    if parts[0] in {"vm"} or "/vm/" in joined or parts[-1].startswith(tuple(str(num) for num in range(100, 120))):
        return "vm"
    if "/services/" in joined or parts[0] == "services":
        return "service"
    if "/config/" in joined or parts[0] == "config":
        return "config"
    if "branding" in joined or "theme" in joined:
        return "branding"
    if "health" in joined or "audit" in joined or "preflight" in joined:
        return "health"
    if "repair" in joined or "fix" in joined:
        return "repair"
    if parts[0] == "maintenance":
        return "maintenance"
    if parts[0] in {"additionals", "gpu"}:
        return "additional"
    if parts[0] == "flows":
        return "install"
    return "maintenance"


def core_risk(path: str) -> str:
    text = path.lower()
    if any(token in text for token in ("wipe", "reset", "rollback", "delete", "normalize-local-storage", "storage/normalize")):
        return "destructive"
    if any(token in text for token in ("install", "repair", "fix", "config", "bootstrap", "create", "attach", "import")):
        return "caution"
    return "safe"


def core_script_metadata(path: str) -> dict:
    text = path.lower()
    metadata: dict = {"phase": core_category(path)}

    def set_vm(vm_id: int, component: str, depends_on: list[str] | None = None):
        metadata["vmId"] = vm_id
        metadata["component"] = component
        if depends_on:
            metadata["dependsOn"] = depends_on

    if text.startswith("config/arr/"):
        set_vm(102, "ARR Config", ["service.arr"])
    elif text.startswith("config/bazarr/"):
        set_vm(102, "Bazarr Config", ["service.arr"])
    elif text.startswith("config/prowlarr/"):
        set_vm(102, "Prowlarr Config", ["service.arr"])
    elif text.startswith("config/qbittorrent/"):
        set_vm(102, "qBittorrent Config", ["service.arr"])
    elif text.startswith("config/seerr/"):
        set_vm(102, "Seerr Config", ["service.jellyseerr"])
    elif text.startswith("config/jellyfin/"):
        set_vm(106, "Jellyfin Config", ["service.jellyfin"])
    elif text.startswith("config/nextcloud/"):
        set_vm(104, "Nextcloud Config", ["service.nextcloud"])
    elif text.startswith("config/immich/"):
        set_vm(106, "Immich Config", ["service.immich"])
    elif text.startswith("config/ollama/"):
        set_vm(106, "Ollama/OpenWebUI Config", ["service.openwebui_ollama"])
    elif text.startswith("config/uptime-kuma/"):
        set_vm(103, "Uptime Kuma Config", ["service.uptime_kuma"])
    elif text.startswith("config/pbs/"):
        set_vm(110, "PBS Config", ["service.pbs"])
    elif text.startswith("vm/101") or "101-truenas" in text:
        set_vm(101, "TrueNAS VM")
    elif text.startswith("vm/102") or "102-docker-arr" in text:
        set_vm(102, "Docker ARR VM")
    elif text.startswith("vm/103") or "103-network" in text:
        set_vm(103, "Network VM")
    elif text.startswith("vm/104") or "104-nextcloud" in text:
        set_vm(104, "Nextcloud VM")
    elif text.startswith("vm/105") or "105-home" in text:
        set_vm(105, "Home Assistant VM")
    elif text.startswith("vm/106") or "106-media" in text:
        set_vm(106, "Docker Media VM")
    elif text.startswith("vm/107") or "107-chia" in text:
        set_vm(107, "Chia VM")
    elif text.startswith("vm/110") or "110-pbs" in text:
        set_vm(110, "PBS VM")

    if text.startswith("config/google-oauth/"):
        metadata["component"] = "Google OAuth Config"
        metadata["dependsOn"] = ["config.post_services"]
    elif text.startswith("config/smtp/"):
        metadata["component"] = "SMTP Config"
        metadata["dependsOn"] = ["config.post_services"]
    elif text == "config/00-run-all-core-config.sh":
        metadata["component"] = "Post-service Config"
        metadata["dependsOn"] = ["install.core_services"]

    return metadata


def core_script_items():
    root = active_core_root()
    if not root:
        return []
    items = []
    for folder in CORE_DISCOVERY_ROOTS:
        base = root / folder
        if not base.exists():
            continue
        for script in sorted(base.rglob("*.sh")):
            rel = script.relative_to(root).as_posix()
            item_id = "core." + rel.replace("/", ".").replace("-", "_").replace(".sh", "")
            item = {
                    "id": item_id,
                    "title": f"Core: {title_from_path(rel)}",
                    "description": f"Imported from homelabv3.1.1-r2: {rel}",
                    "category": core_category(rel),
                    "target": f"core:{rel}",
                    "riskLevel": core_risk(rel),
                    "implementation": "ready",
                    "defaultOrder": 1000 + len(items),
                    "tags": ["v3.1.1-r2", *rel.split("/")[:2]],
                }
            item.update(core_script_metadata(rel))
            items.append(item)
    return items


def script_catalog():
    catalog = read_json(SCRIPT_CATALOG, {"items": [], "groups": []})
    items = list(catalog.get("items", []))
    seen_targets = {item.get("target") for item in items}
    for item in core_script_items():
        if item.get("target") in seen_targets:
            continue
        items.append(item)
        seen_targets.add(item.get("target"))
    return {"items": items, "groups": catalog.get("groups", [])}


def script_items():
    return script_catalog().get("items", [])


def script_groups():
    return script_catalog().get("groups", [])


def script_item_by_id(script_id: str):
    return next((item for item in script_items() if item.get("id") == script_id), None)


def script_item_by_target(target: str):
    return next((item for item in script_items() if item.get("target") == target), None)


def script_group_by_id(group_id: str):
    return next((group for group in script_groups() if group.get("id") == group_id), None)


def allowlisted_targets() -> set[str]:
    targets = {step["target"] for step in guided_steps()}
    targets.update(item["target"] for item in script_items())
    for pack in branding_packs():
        targets.update(pack.get("targets", {}).values())
    targets.update(
        {
            "tasks/health/full-health.sh",
            "tasks/repair/gpu-passthrough.sh",
            "tasks/support/create-support-bundle.sh",
        }
    )
    return targets


def resolve_target(target: str) -> Path:
    if target.startswith("core:"):
        root = active_core_root()
        if not root:
            raise FileNotFoundError("core script payload not found")
        relative = target.split(":", 1)[1]
        candidate = (root / relative).resolve()
        if not str(candidate).startswith(str(root)):
            raise ValueError("core target escapes core root")
        if not candidate.exists():
            raise FileNotFoundError(f"core target not found: {relative}")
        if target not in allowlisted_targets():
            raise PermissionError(f"target is not allowlisted: {target}")
        return candidate

    candidate = (AGENT / target).resolve()
    agent_root = AGENT.resolve()
    if not str(candidate).startswith(str(agent_root)):
        raise ValueError("target escapes agent root")
    if not candidate.exists():
        raise FileNotFoundError(f"target not found: {target}")
    if target not in allowlisted_targets():
        raise PermissionError(f"target is not allowlisted: {target}")
    return candidate


def runs():
    return read_json(RUNS_FILE, [])


def save_run(run):
    with lock:
        data = [item for item in runs() if item["id"] != run["id"]]
        data.insert(0, run)
        write_json(RUNS_FILE, data[:200])


def run_status(run_id: str) -> str | None:
    run = next((item for item in runs() if item.get("id") == run_id), None)
    return run.get("status") if run else None


def append_run_log(run, text: str) -> None:
    log_path = Path(run.get("logPath", ""))
    if not log_path:
        return
    try:
        log_path.parent.mkdir(parents=True, exist_ok=True)
        with log_path.open("ab") as log:
            log.write(text.encode())
    except Exception:
        return


def read_log_tail(log_path: Path, max_bytes: int = 60000) -> str:
    if not log_path.exists():
        return ""
    with log_path.open("rb") as log:
        log.seek(0, os.SEEK_END)
        size = log.tell()
        log.seek(max(0, size - max_bytes), os.SEEK_SET)
        raw = log.read(max_bytes)
    return raw.decode("utf-8", errors="replace")


def pbs_failure_detected(log_path: Path) -> bool:
    tail = read_log_tail(log_path, 120000).lower()
    return (
        "config/pbs/01-pbs-backup-automation.sh" in tail
        or "pbs-backup-automation" in tail
        or "pbs-pi-a" in tail and "fingerprint" in tail
    )


def mark_pbs_needs_repair(run: dict, log) -> None:
    repair_id = "repair.pbs_backup_storage"
    repair_item = script_item_by_id(repair_id)
    if not repair_item:
        return
    run["needsRepair"] = {
        "id": repair_id,
        "title": repair_item.get("title", "Repair PBS backup storage"),
        "target": repair_item.get("target"),
        "reason": "PBS backup storage fingerprint/config failed during post-service config.",
    }
    update_script_status(repair_item["target"], "failed", repair_item.get("title", "Repair PBS backup storage"))
    log.write(
        b"\nNeeds repair: PBS backup storage.\n"
        b"Run repair.pbs_backup_storage from the panel, then resume Full Homelab install.\n"
    )


def reconcile_interrupted_runs() -> None:
    changed = False
    data = runs()
    with lock:
        live_ids = set(active_run_ids)
    for run in data:
        if run.get("status") not in ("running", "queued"):
            continue
        if run.get("id") in live_ids:
            continue
        run["status"] = "failed"
        run["exitCode"] = 130
        run["finishedAt"] = run.get("finishedAt") or now()
        run["interrupted"] = True
        append_run_log(
            run,
            f"\nInterrupted: {now()}\n"
            "The agent process restarted or was updated while this run was active, so the worker was lost.\n"
            "Do not clean/bootstrap/update the remote agent during an install. Open the tunnel and run Quick Install again to resume completed steps.\n",
        )
        changed = True
    if changed:
        write_json(RUNS_FILE, data[:200])


def reset_install_state() -> dict:
    cancelled = []
    with lock:
        process_items = list(running_processes.items())
    for run_id, proc in process_items:
        if proc.poll() is None:
            proc.terminate()
            cancelled.append(run_id)

    data = runs()
    for run in data:
        if run.get("status") in ("running", "queued"):
            run["status"] = "cancelled"
            run["exitCode"] = -15
            run["finishedAt"] = now()
            append_run_log(run, f"\nCancelled: {now()}\nInstall state was reset from the Homelabv4 panel.\n")
            if run.get("id") not in cancelled:
                cancelled.append(run.get("id"))
    write_json(RUNS_FILE, data[:200])

    write_json(STEPS_FILE, [])
    write_json(SCRIPT_STATES_FILE, [])
    return {
        "ok": True,
        "cancelledRuns": [run_id for run_id in cancelled if run_id],
        "steps": [],
        "scripts": [],
        "runs": runs(),
    }


def clear_runs_and_logs() -> dict:
    with lock:
        if running_processes:
            raise RuntimeError("cannot clear runs while scripts are running")
    write_json(RUNS_FILE, [])
    for log_file in LOGS.glob("*.log"):
        try:
            log_file.unlink()
        except FileNotFoundError:
            pass
    return {"ok": True, "output": "Runs and agent log files were cleared."}


def update_step_status(target: str, status: str, title: str = ""):
    steps = read_json(STEPS_FILE, [])
    step_id = None
    step_title = title
    for step in guided_steps():
        if step["target"] == target:
            step_id = step["id"]
            step_title = step["title"]
            break
    if not step_id:
        return
    steps = [item for item in steps if item.get("id") != step_id]
    steps.append({"id": step_id, "status": status, "updatedAt": now(), "title": step_title})
    write_json(STEPS_FILE, steps)


def update_script_status(target: str, status: str, title: str = ""):
    item = script_item_by_target(target)
    if not item:
        return
    states = read_json(SCRIPT_STATES_FILE, [])
    states = [entry for entry in states if entry.get("id") != item["id"]]
    states.append(
        {
            "id": item["id"],
            "status": status,
            "updatedAt": now(),
            "title": title or item["title"],
            "target": target,
        }
    )
    write_json(SCRIPT_STATES_FILE, states)


def script_status_by_id(script_id: str) -> str | None:
    for entry in read_json(SCRIPT_STATES_FILE, []):
        if entry.get("id") == script_id:
            return entry.get("status")
    return None


def run_environment():
    env = os.environ.copy()
    env.update(
        {
            "HOMELABV4_ROOT": str(ROOT),
            "HOMELABV4_AGENT": str(AGENT),
            "HOMELABV4_STATE": str(STATE),
        }
    )
    return env


def command_for_target(target: str, script: Path) -> list[str]:
    if target.startswith("core:"):
        root = active_core_root()
        if not root:
            raise FileNotFoundError("core script payload not found")
        relative = target.split(":", 1)[1]
        return ["bash", str(root / "bin" / "homelab"), "run", relative]
    return ["bash", str(script)]


REBOOT_REQUESTED_EXIT_CODE = 194


def run_completed_successfully(code: int) -> bool:
    return code in (0, REBOOT_REQUESTED_EXIT_CODE)


def spawn_run(target: str, title: str | None = None):
    script = resolve_target(target)
    catalog_item = script_item_by_target(target)
    run_title = title or (catalog_item.get("title") if catalog_item else target)
    run_id = str(uuid.uuid4())
    log_path = LOGS / f"{run_id}.log"
    run = {
        "id": run_id,
        "target": target,
        "title": run_title,
        "status": "running",
        "startedAt": now(),
        "logPath": str(log_path),
    }
    save_run(run)
    update_step_status(target, "running", run_title)
    update_script_status(target, "running", run_title)

    def worker():
        code = 1
        with lock:
            active_run_ids.add(run_id)
        try:
            with log_path.open("ab") as log:
                log.write(f"Homelabv4 run {run_id}\nTarget: {target}\nStarted: {now()}\n\n".encode())
                log.flush()
                proc = subprocess.Popen(command_for_target(target, script), stdout=log, stderr=subprocess.STDOUT, cwd=str(AGENT), env=run_environment())
                with lock:
                    running_processes[run_id] = proc
                code = proc.wait()
                with lock:
                    running_processes.pop(run_id, None)
                log.write(f"\nFinished: {now()}\nExit code: {code}\n".encode())
        except Exception as exc:
            code = 1
            append_run_log(run, f"\nAGENT_WORKER_ERROR: {exc}\n{traceback.format_exc()}\n")
        finally:
            with lock:
                active_run_ids.discard(run_id)
        if run_status(run_id) == "cancelled":
            return
        run["exitCode"] = code
        run["finishedAt"] = now()
        run["status"] = "done" if run_completed_successfully(code) else "failed"
        if code == REBOOT_REQUESTED_EXIT_CODE:
            run["rebootRequested"] = True
            run["resumeGroupId"] = "quick-install"
        save_run(run)
        final_status = "done" if run_completed_successfully(code) else "failed"
        update_step_status(target, final_status, run_title)
        update_script_status(target, final_status, run_title)

    threading.Thread(target=worker, daemon=True).start()
    return run


def spawn_script_item(script_id: str):
    item = script_item_by_id(script_id)
    if not item:
        raise ValueError(f"script not found: {script_id}")
    return spawn_run(item["target"], item["title"])


def spawn_script_sequence(sequence_id: str, title: str, item_ids: list[str], skip_completed: bool = False):
    seen = set()
    requested_item_ids = []
    group_items = []
    skipped_completed = []
    for item_id in item_ids:
        if item_id in seen:
            continue
        seen.add(item_id)
        requested_item_ids.append(item_id)
        item = script_item_by_id(item_id)
        if not item:
            raise ValueError(f"{sequence_id} references missing script: {item_id}")
        if skip_completed and script_status_by_id(item_id) in ("done", "skipped"):
            skipped_completed.append(item)
            continue
        script = resolve_target(item["target"])
        group_items.append((item, script))
    if not group_items and not skipped_completed:
        raise ValueError("custom run has no scripts")

    run_id = str(uuid.uuid4())
    log_path = LOGS / f"{run_id}.log"
    run = {
        "id": run_id,
        "target": f"script-group:{sequence_id}",
        "title": title,
        "status": "running",
        "startedAt": now(),
        "logPath": str(log_path),
        "itemIds": requested_item_ids,
    }
    save_run(run)

    if not group_items:
        with log_path.open("ab") as log:
            log.write(f"Homelabv4 group run {run_id}\nGroup: {title}\nStarted: {now()}\n\n".encode())
            log.write(b"All selected scripts were already completed; nothing to run.\n")
            for item in skipped_completed:
                log.write(f"Skipped completed script: {item.get('title')} ({item.get('id')})\n".encode())
            log.write(f"\nGroup finished: {now()}\nExit code: 0\n".encode())
        run["exitCode"] = 0
        run["finishedAt"] = now()
        run["status"] = "done"
        save_run(run)
        return run

    def worker():
        final_code = 0
        reboot_requested = False
        with lock:
            active_run_ids.add(run_id)
        try:
            with log_path.open("ab") as log:
                log.write(f"Homelabv4 group run {run_id}\nGroup: {title}\nStarted: {now()}\n\n".encode())
                if skipped_completed:
                    for item in skipped_completed:
                        log.write(f"Skipped completed script: {item.get('title')} ({item.get('id')})\n".encode())
                    log.write(b"\n")
                log.flush()
                for index, (item, script) in enumerate(group_items, start=1):
                    if run_status(run_id) == "cancelled":
                        final_code = -15
                        log.write(b"\nStopping group because the run was cancelled.\n")
                        break
                    target = item["target"]
                    step_title = item["title"]
                    log.write(f"\n=== [{index}/{len(group_items)}] {step_title} ===\nTarget: {target}\nStarted: {now()}\n\n".encode())
                    log.flush()
                    update_step_status(target, "running", step_title)
                    update_script_status(target, "running", step_title)
                    proc = subprocess.Popen(command_for_target(target, script), stdout=log, stderr=subprocess.STDOUT, cwd=str(AGENT), env=run_environment())
                    with lock:
                        running_processes[run_id] = proc
                    code = proc.wait()
                    with lock:
                        running_processes.pop(run_id, None)
                    if run_status(run_id) == "cancelled":
                        final_code = -15
                        log.write(b"\nStopping group because the run was cancelled.\n")
                        break
                    if run_completed_successfully(code):
                        final_status = "done"
                    elif item.get("stopOnFailure", True):
                        final_status = "failed"
                    else:
                        final_status = "warn"
                    update_step_status(target, final_status, step_title)
                    update_script_status(target, final_status, step_title)
                    log.write(f"\nFinished step: {now()}\nExit code: {code}\n".encode())
                    log.flush()
                    if code == REBOOT_REQUESTED_EXIT_CODE:
                        final_code = 0
                        log.write(b"\nStopping group because this step scheduled a Proxmox reboot. Reconnect after reboot and run the group again; completed steps are idempotent.\n")
                        reboot_requested = True
                        run["rebootRequested"] = True
                        run["resumeGroupId"] = "quick-install"
                        save_run(run)
                        break
                    if code != 0:
                        if item.get("id") == "config.post_services" and pbs_failure_detected(log_path):
                            mark_pbs_needs_repair(run, log)
                        if item.get("stopOnFailure", True):
                            final_code = code
                            log.write(b"\nStopping group because this script failed and stopOnFailure is enabled.\n")
                            break
                        log.write(b"\nContinuing group because this script is marked stopOnFailure=false.\n")
                log.write(f"\nGroup finished: {now()}\nExit code: {final_code}\n".encode())
        except Exception as exc:
            final_code = 1
            append_run_log(run, f"\nAGENT_WORKER_ERROR: {exc}\n{traceback.format_exc()}\n")
        finally:
            with lock:
                running_processes.pop(run_id, None)
                active_run_ids.discard(run_id)
        if run_status(run_id) == "cancelled":
            return
        run["exitCode"] = final_code
        run["finishedAt"] = now()
        run["status"] = "done" if final_code == 0 else "failed"
        if reboot_requested:
            run["rebootRequested"] = True
            run["resumeGroupId"] = "quick-install"
        save_run(run)

    threading.Thread(target=worker, daemon=True).start()
    return run


def stability_gate_status():
    return read_json(
        STABILITY_GATE_FILE,
        {
            "parallelEligible": False,
            "cause": "not-run",
            "reasons": ["stability-gate-not-run"],
            "maxParallel": 0,
        },
    )


OLLAMA_LIBRARY_URL = "https://ollama.com/library"
OLLAMA_SEARCH_URL = "https://ollama.com/search"
OLLAMA_LIBRARY_CACHE_TTL_SECONDS = 12 * 60 * 60
OLLAMA_LIBRARY_MIN_FULL_COUNT = 80
OLLAMA_LIBRARY_SEARCH_MAX_PAGES = 40


def strip_html_tags(value: str) -> str:
    text = re.sub(r"<[^>]+>", " ", value or "")
    return re.sub(r"\s+", " ", html.unescape(text)).strip()


def normalize_ollama_model_name(name: str) -> str:
    cleaned = str(name or "").strip().lower()
    return cleaned[:-7] if cleaned.endswith(":latest") else cleaned


def ollama_model_tokens(model: dict) -> list[str]:
    tokens = [str(model.get("name", "")), str(model.get("family", "")), str(model.get("sizeLabel", ""))]
    tokens.extend(str(item) for item in model.get("sizes", []) if item)
    return tokens


def ollama_parameter_size_b(tokens: list[str]) -> float:
    max_size = 0.0
    for token in tokens:
        for value, unit in re.findall(r"(?i)(\d+(?:\.\d+)?)\s*([bm])\b", token):
            parsed = float(value)
            size_b = parsed if unit.lower() == "b" else parsed / 1000.0
            max_size = max(max_size, size_b)
    return max_size


def estimate_ollama_ram_gb(tokens: list[str]) -> int:
    params_b = ollama_parameter_size_b(tokens)
    if params_b <= 0:
        return 0
    if params_b <= 0.7:
        return 2
    if params_b <= 1.5:
        return 3
    if params_b <= 4:
        return 5
    if params_b <= 8:
        return 8
    if params_b <= 14:
        return 14
    if params_b <= 32:
        return 28
    if params_b <= 72:
        return 56
    return int(params_b * 0.75 + 6)


def enrich_ollama_model(model: dict, source: str) -> dict:
    result = dict(model)
    result.setdefault("family", str(result.get("name", "")).split(":")[0])
    result.setdefault("sourceUrl", f"{OLLAMA_LIBRARY_URL}/{str(result.get('family') or result.get('name')).split(':')[0]}")
    result.setdefault("tags", [])
    result.setdefault("source", source)
    sizes = [str(item) for item in result.get("sizes", []) if item]
    if sizes and not result.get("sizeLabel"):
        result["sizeLabel"] = " / ".join(sizes[:5])
    result.setdefault("sizeLabel", "unknown")
    ram_gb = estimate_ollama_ram_gb(ollama_model_tokens(result))
    if ram_gb and not result.get("estimatedRamGb"):
        result["estimatedRamGb"] = ram_gb
    return result


def fetch_ollama_page(url: str, extra_headers: dict[str, str] | None = None) -> str:
    headers = {
        "User-Agent": (
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
            "AppleWebKit/537.36 (KHTML, like Gecko) "
            "Chrome/125.0.0.0 Safari/537.36"
        ),
        "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
        "Accept-Language": "en-US,en;q=0.9",
        "Cache-Control": "no-cache",
    }
    headers.update(extra_headers or {})
    request = urllib.request.Request(
        url,
        headers=headers,
    )
    with urllib.request.urlopen(request, timeout=12) as response:
        return response.read().decode("utf-8", errors="replace")


def parse_ollama_catalog_blocks(html_text: str) -> list[dict]:
    models: list[dict] = []
    seen: set[str] = set()
    for block_match in re.finditer(r"(?is)<(?:li|a)\b[^>]*x-test-model[^>]*>(.*?)</(?:li|a)>", html_text):
        block = block_match.group(1)
        title_match = re.search(r"(?is)x-test-model-title[^>]*\btitle=(?:'([^']+)'|\"([^\"]+)\")", block)
        raw_title = (
            title_match.group(1)
            if title_match and title_match.group(1) is not None
            else (title_match.group(2) if title_match else "")
        )
        href_match = re.search(r"(?is)href=['\"]?/library/([^'\"#?]+)['\"]?", block)
        raw_name = raw_title or (href_match.group(1) if href_match else "")
        name = html.unescape(raw_name).strip().split("/")[-1]
        if not name:
            continue
        normalized = normalize_ollama_model_name(name)
        if normalized in seen:
            continue
        seen.add(normalized)

        description_match = re.search(r"(?is)<p\b[^>]*>(.*?)</p>", block)
        capabilities = [
            strip_html_tags(match.group(1))
            for match in re.finditer(r"(?is)<span\b[^>]*x-test-capability[^>]*>(.*?)</span>", block)
        ]
        sizes = [
            strip_html_tags(match.group(1))
            for match in re.finditer(r"(?is)<span\b[^>]*x-test-size[^>]*>(.*?)</span>", block)
        ]
        pulls_match = re.search(r"(?is)<span\b[^>]*x-test-pull-count[^>]*>(.*?)</span>", block)
        updated_match = re.search(r"(?is)<span\b[^>]*x-test-updated[^>]*>(.*?)</span>", block)
        tags = [item for item in capabilities if item]
        size_label = " / ".join(sizes[:5]) if sizes else "unknown"
        model = enrich_ollama_model(
            {
                "name": name,
                "family": name.split(":")[0],
                "sizeLabel": size_label,
                "sourceUrl": f"{OLLAMA_LIBRARY_URL}/{name.split(':')[0]}",
                "tags": tags,
                "description": strip_html_tags(description_match.group(1)) if description_match else "",
                "sizes": sizes,
                "pulls": strip_html_tags(pulls_match.group(1)) if pulls_match else "",
                "updated": strip_html_tags(updated_match.group(1)) if updated_match else "",
            },
            "ollama-library",
        )
        models.append(model)
    return models


def parse_ollama_library_catalog(html_text: str) -> dict:
    return {"models": parse_ollama_catalog_blocks(html_text), "packs": []}


def parse_ollama_search_page(html_text: str) -> tuple[list[dict], str | None]:
    models = parse_ollama_catalog_blocks(html_text)
    next_match = re.search(r"(?is)hx-get=[\"'](/search\?[^\"']+)[\"']", html_text)
    if not next_match:
        return models, None
    next_url = html.unescape(next_match.group(1))
    if not next_url.startswith("http"):
        next_url = f"https://ollama.com{next_url}"
    return models, next_url


def fetch_paginated_search_models() -> list[dict]:
    models: list[dict] = []
    seen: set[str] = set()
    next_url = f"{OLLAMA_SEARCH_URL}?sort=popular"
    for _ in range(OLLAMA_LIBRARY_SEARCH_MAX_PAGES):
        text = fetch_ollama_page(next_url, {"HX-Request": "true"})
        page_models, next_candidate = parse_ollama_search_page(text)
        for model in page_models:
            key = normalize_ollama_model_name(str(model.get("name", "")))
            if not key or key in seen:
                continue
            seen.add(key)
            models.append(model)
        if not next_candidate:
            break
        if next_candidate == next_url:
            break
        next_url = next_candidate
    return models


def fetch_ollama_library_catalog() -> dict:
    catalog = parse_ollama_library_catalog(fetch_ollama_page(OLLAMA_LIBRARY_URL))
    if len(catalog["models"]) >= OLLAMA_LIBRARY_MIN_FULL_COUNT:
        return catalog

    search_models = fetch_paginated_search_models()
    if not search_models:
        raise ValueError("ollama library returned no models")

    merged: list[dict] = []
    seen: set[str] = set()
    for model in catalog["models"] + search_models:
        key = normalize_ollama_model_name(str(model.get("name", "")))
        if not key or key in seen:
            continue
        seen.add(key)
        merged.append(model)
    if not merged:
        raise ValueError("ollama library returned no models")
    return {"models": merged, "packs": []}


def cached_ollama_library_catalog() -> dict | None:
    cached = read_json(OLLAMA_LIBRARY_CACHE, {})
    if not cached.get("models"):
        return None
    fetched_at = cached.get("fetchedAt")
    try:
        fetched_ts = dt.datetime.fromisoformat(str(fetched_at).replace("Z", "+00:00")).timestamp()
    except Exception:
        fetched_ts = 0
    if time.time() - fetched_ts > OLLAMA_LIBRARY_CACHE_TTL_SECONDS:
        return None
    return {"models": cached.get("models", []), "packs": []}


def merge_ollama_catalogs(primary: dict, fallback: dict) -> dict:
    merged: list[dict] = []
    seen: set[str] = set()
    for source_name, catalog in (("bundled", fallback), ("ollama-library", primary)):
        for item in catalog.get("models", []):
            model = enrich_ollama_model(item, source_name)
            key = normalize_ollama_model_name(str(model.get("name", "")))
            if not key or key in seen:
                continue
            seen.add(key)
            merged.append(model)
    merged.sort(key=lambda item: (int(item.get("estimatedRamGb") or 999), str(item.get("name", "")).lower()))
    return {"models": merged, "packs": fallback.get("packs", [])}


def ollama_catalog():
    bundled = read_json(OLLAMA_CATALOG, {"models": [], "packs": []})
    cached = cached_ollama_library_catalog()
    if cached:
        return merge_ollama_catalogs(cached, bundled)
    try:
        live = fetch_ollama_library_catalog()
        write_json(
            OLLAMA_LIBRARY_CACHE,
            {
                "fetchedAt": now(),
                "sourceUrl": OLLAMA_LIBRARY_URL,
                "models": live.get("models", []),
            },
        )
        return merge_ollama_catalogs(live, bundled)
    except Exception:
        stale = read_json(OLLAMA_LIBRARY_CACHE, {})
        if stale.get("models"):
            return merge_ollama_catalogs({"models": stale.get("models", []), "packs": []}, bundled)
        return {
            "models": [enrich_ollama_model(model, "bundled") for model in bundled.get("models", [])],
            "packs": bundled.get("packs", []),
        }


def ollama_pack_models(pack_id: str) -> list[str]:
    for pack in ollama_catalog().get("packs", []):
        if pack.get("id") == pack_id:
            return [str(model) for model in pack.get("models", [])]
    return []


OLLAMA_MODEL_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]*(/[A-Za-z0-9][A-Za-z0-9_.-]*)?(:[A-Za-z0-9][A-Za-z0-9_.-]*)?$")


def validate_ollama_models(models: list[str]) -> list[str]:
    cleaned: list[str] = []
    seen: set[str] = set()
    for raw in models:
        model = str(raw).strip()
        if not model:
            continue
        if not OLLAMA_MODEL_RE.match(model):
            raise ValueError(f"invalid Ollama model name: {model}")
        if model in seen:
            continue
        cleaned.append(model)
        seen.add(model)
    return cleaned


def parse_json_object(text: str):
    start = text.find("{")
    end = text.rfind("}")
    if start < 0 or end < start:
        raise ValueError("command did not return a JSON object")
    return json.loads(text[start : end + 1])


def vm106_ollama_remote_json() -> dict:
    script = r'''
set -Eeuo pipefail
ROOT="${HOMELABV4_ROOT:-/opt/homelabv4}"
AGENT="${HOMELABV4_AGENT:-$ROOT/agent}"
for candidate in \
  "$ROOT/core/backend/v3.0/utils/remote.sh" \
  "$AGENT/core/backend/v3.0/utils/remote.sh" \
  "$ROOT/core/agent/core/backend/v3.0/utils/remote.sh"
do
  if [[ -f "$candidate" ]]; then
    source "$candidate"
    rssh 106 'sudo python3 -' <<'PY'
import json
import os
import re
import subprocess
from datetime import datetime, timezone
from pathlib import Path

def run(cmd, timeout=12):
    try:
        result = subprocess.run(cmd, shell=True, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
        return result.returncode, result.stdout.strip()
    except Exception as exc:
        return 124, str(exc)

def ok(cmd, timeout=8):
    code, _ = run(cmd, timeout)
    return code == 0

def docker_status(name):
    code, out = run(f"docker ps -a --filter name=^/{name}$ --format '{{{{.Status}}}}' | head -n1", 8)
    return out if code == 0 and out else "missing"

def read_file(path):
    try:
        return Path(path).read_text(errors="ignore")
    except Exception:
        return ""

mount_path = "/mnt/ollama"
_, mount_source = run(f"findmnt -rn -o SOURCE {mount_path} | head -n1", 8)
mount_ok = bool(mount_source)
fstab_ok = bool(re.search(r"\s/mnt/ollama\s", read_file("/etc/fstab")))

mount_writable = False
if Path(mount_path).is_dir():
    try:
        marker = Path(mount_path) / ".homelabv4-write-test"
        marker.write_text(datetime.now(timezone.utc).isoformat() + "\n")
        marker.unlink(missing_ok=True)
        mount_writable = True
    except Exception:
        mount_writable = False

compose = read_file("/opt/homelab/ollama/docker-compose.yml")
compose_volume = ""
match = re.search(r"(?m)^\s*-\s*([^#\n]+:/root/\.ollama)\s*$", compose)
if match:
    compose_volume = match.group(1).strip()

docker_ok = ok("docker version >/dev/null 2>&1", 8)
ollama_status = docker_status("hb-ollama") if docker_ok else "docker-unavailable"
openwebui_status = docker_status("hb-openwebui") if docker_ok else "docker-unavailable"
ollama_api_ok = ok("curl -fsS --max-time 4 http://127.0.0.1:11434/api/tags >/dev/null", 6)
openwebui_http_ok = ok("curl -fsS --max-time 4 http://127.0.0.1:3000 >/dev/null", 6)

installed = []
if docker_ok and ollama_api_ok:
    _, list_out = run("docker exec hb-ollama ollama list 2>/dev/null", 20)
    for line in list_out.splitlines()[1:]:
        parts = line.split()
        if parts:
            installed.append(parts[0])

_, disk = run(f"df -h {mount_path} 2>/dev/null || true", 8)
_, logs_tail = run("docker logs hb-ollama --tail=80 2>&1 || true", 12)
_, dri_listing = run("ls -lah /dev/dri 2>/dev/null || true", 8)
_, lspci = run("lspci -nnk 2>/dev/null | grep -EA6 'VGA|Display|3D|Intel|Raptor Lake|UHD|i915|xe' || true", 8)
_, driver_summary = run("printf 'lsmod:\\n'; lsmod 2>/dev/null | grep -E '(^i915|^xe|drm)' || true; printf '\\ndmesg:\\n'; dmesg -T 2>/dev/null | grep -Ei 'i915|xe|drm|firmware|guC|HuC|renderD128' | tail -80 || true", 15)

data = {
    "checkedAt": datetime.now(timezone.utc).isoformat(),
    "vmId": 106,
    "vmHost": "192.168.50.106",
    "sshOk": True,
    "dockerOk": docker_ok,
    "ollamaContainerStatus": ollama_status,
    "openWebuiContainerStatus": openwebui_status,
    "ollamaApiOk": ollama_api_ok,
    "openWebuiHttpOk": openwebui_http_ok,
    "mountPath": mount_path,
    "mountOk": mount_ok,
    "mountSource": mount_source,
    "fstabOk": fstab_ok,
    "mountWritable": mount_writable,
    "composeVolume": compose_volume,
    "composeUsesTank": compose_volume.startswith("/mnt/ollama:"),
    "disk": disk,
    "modelCount": len(installed),
    "installedModels": installed,
    "containerLogsTail": logs_tail,
    "gpu": {
        "renderD128": Path("/dev/dri/renderD128").exists(),
        "driListing": dri_listing,
        "driverSummary": driver_summary,
        "lspci": lspci,
        "i915Modinfo": ok("modinfo i915 >/dev/null 2>&1", 8),
        "xeModinfo": ok("modinfo xe >/dev/null 2>&1", 8),
    },
}
print(json.dumps(data, ensure_ascii=False))
PY
    exit $?
  fi
done
echo "remote helper not found" >&2
exit 3
'''
    output = subprocess.check_output(["bash", "-lc", script], stderr=subprocess.STDOUT, text=True, timeout=75, cwd=str(AGENT), env=run_environment())
    return parse_json_object(output)


def ai_ollama_status() -> dict:
    catalog = ollama_catalog()
    gate = stability_gate_status()
    data = {
        "checkedAt": now(),
        "vmId": 106,
        "vmHost": "192.168.50.106",
        "sshOk": False,
        "dockerOk": False,
        "ollamaContainerStatus": "unknown",
        "openWebuiContainerStatus": "unknown",
        "ollamaApiOk": False,
        "openWebuiHttpOk": False,
        "mountPath": "/mnt/ollama",
        "mountOk": False,
        "mountSource": "",
        "fstabOk": False,
        "mountWritable": False,
        "composeVolume": "",
        "composeUsesTank": False,
        "disk": "",
        "modelCount": 0,
        "installedModels": [],
        "missingDefaultModels": ollama_pack_models("homelab-default"),
        "missingCreatorModels": ollama_pack_models("bacmaster-ai-creator-full"),
        "containerLogsTail": "",
        "gpu": {
            "renderD128": False,
            "driListing": "",
            "driverSummary": "",
            "lspci": "",
            "i915Modinfo": False,
            "xeModinfo": False,
        },
        "catalog": catalog,
        "stabilityGate": gate,
    }
    try:
        remote = vm106_ollama_remote_json()
        data.update(remote)
        installed = {normalize_ollama_model_name(str(model)) for model in data.get("installedModels", [])}
        data["missingDefaultModels"] = [
            model for model in ollama_pack_models("homelab-default") if normalize_ollama_model_name(model) not in installed
        ]
        data["missingCreatorModels"] = [
            model for model in ollama_pack_models("bacmaster-ai-creator-full") if normalize_ollama_model_name(model) not in installed
        ]
    except Exception as exc:
        data["error"] = str(exc)
    data["catalog"] = catalog
    data["stabilityGate"] = gate
    return data


def spawn_agent_script_run(target: str, title: str, args: list[str] | None = None):
    script = (AGENT / target).resolve()
    agent_root = AGENT.resolve()
    if not str(script).startswith(str(agent_root)):
        raise ValueError("target escapes agent root")
    if not script.exists():
        raise FileNotFoundError(f"target not found: {target}")
    run_id = str(uuid.uuid4())
    log_path = LOGS / f"{run_id}.log"
    run = {
        "id": run_id,
        "target": target,
        "title": title,
        "status": "running",
        "startedAt": now(),
        "logPath": str(log_path),
    }
    save_run(run)
    update_script_status(target, "running", title)

    def worker():
        code = 1
        with lock:
            active_run_ids.add(run_id)
        try:
            with log_path.open("ab") as log:
                log.write(f"Homelabv4 run {run_id}\nTarget: {target}\nStarted: {now()}\n\n".encode())
                log.flush()
                command = ["bash", str(script), *(args or [])]
                proc = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT, cwd=str(AGENT), env=run_environment())
                with lock:
                    running_processes[run_id] = proc
                code = proc.wait()
                with lock:
                    running_processes.pop(run_id, None)
                log.write(f"\nFinished: {now()}\nExit code: {code}\n".encode())
        except Exception as exc:
            code = 1
            append_run_log(run, f"\nAGENT_WORKER_ERROR: {exc}\n{traceback.format_exc()}\n")
        finally:
            with lock:
                running_processes.pop(run_id, None)
                active_run_ids.discard(run_id)
        if run_status(run_id) == "cancelled":
            return
        run["exitCode"] = code
        run["finishedAt"] = now()
        run["status"] = "done" if code == 0 else "failed"
        save_run(run)
        update_script_status(target, run["status"], title)

    threading.Thread(target=worker, daemon=True).start()
    return run


def spawn_ollama_pull(body: dict):
    requested: list[str] = []
    pack_id = str(body.get("packId") or "").strip()
    if pack_id:
        requested.extend(ollama_pack_models(pack_id))
        if not requested:
            raise ValueError(f"unknown Ollama model pack: {pack_id}")
    models = body.get("models") or []
    if not isinstance(models, list):
        raise ValueError("models must be an array")
    requested.extend(str(model) for model in models)
    cleaned = validate_ollama_models(requested)
    request_id = str(uuid.uuid4())
    request_path = STATE / f"ollama-pull-{request_id}.json"
    write_json(
        request_path,
        {
            "id": request_id,
            "packId": pack_id or "custom",
            "models": cleaned,
            "createdAt": now(),
        },
    )
    title = "Pull Bacmaster's AI Creator models" if pack_id == "bacmaster-ai-creator-full" else "Pull Ollama models"
    return spawn_agent_script_run("tasks/ai/ollama-pull-models.sh", title, [str(request_path)])


def ensure_stability_gate_allows_parallel():
    gate = stability_gate_status()
    if gate.get("parallelEligible") is True:
        return gate
    reasons = gate.get("reasons") or [gate.get("cause") or "unknown"]
    raise ValueError(f"Parallel install is blocked by Stability Gate: {', '.join(str(reason) for reason in reasons)}")


def item_resource_locks(item: dict) -> set[str]:
    locks = set(item.get("resourceLocks") or [])
    vm_id = item.get("vmId")
    if vm_id:
        locks.add(f"vm:{vm_id}")
    item_id = item.get("id", "")
    target = item.get("target", "")
    tags = set(item.get("tags") or [])
    if item_id in {"vm.vm106_docker_media", "vm.vm107_chia_farmer", "repair.gpu_passthrough"} or {"gpu", "chia"} & tags:
        locks.add("passthrough")
    if item_id in {"install.storage_fresh", "vm.vm101_truenas", "install.truenas_post_config"} or "storage" in tags or "truenas" in tags:
        locks.add("proxmox-storage")
    if "iommu" in item_id or "enable-iommu" in target:
        locks.add("iommu")
    return locks


def prepare_parallel_wave_items(waves: list[list[str]], skip_completed: bool):
    prepared_waves = []
    skipped = []
    requested = []
    seen = set()
    for wave in waves:
        prepared_wave = []
        for item_id in wave:
            if item_id in seen:
                continue
            seen.add(item_id)
            requested.append(item_id)
            item = script_item_by_id(item_id)
            if not item:
                raise ValueError(f"parallel group references missing script: {item_id}")
            if skip_completed and script_status_by_id(item_id) in ("done", "skipped"):
                skipped.append(item)
                continue
            script = resolve_target(item["target"])
            prepared_wave.append((item, script))
        if prepared_wave:
            prepared_waves.append(prepared_wave)
    return requested, skipped, prepared_waves


def spawn_parallel_script_group(group: dict):
    ensure_stability_gate_allows_parallel()
    waves = group.get("parallelWaves") or []
    if not isinstance(waves, list) or not waves:
        raise ValueError(f"parallel group has no parallelWaves: {group.get('id')}")
    max_parallel = int(group.get("maxParallel") or stability_gate_status().get("maxParallel") or 2)
    max_parallel = max(1, min(max_parallel, 2))
    requested, skipped_completed, prepared_waves = prepare_parallel_wave_items(waves, bool(group.get("skipCompleted", False)))
    if not prepared_waves and not skipped_completed:
        raise ValueError("parallel run has no scripts")

    run_id = str(uuid.uuid4())
    log_path = LOGS / f"{run_id}.log"
    run = {
        "id": run_id,
        "target": f"script-group:{group.get('id')}",
        "title": group.get("title", "Parallel script group"),
        "status": "running",
        "startedAt": now(),
        "logPath": str(log_path),
        "itemIds": requested,
    }
    save_run(run)

    if not prepared_waves:
        with log_path.open("ab") as log:
            log.write(f"Homelabv4 parallel group run {run_id}\nGroup: {run['title']}\nStarted: {now()}\n\n".encode())
            log.write(b"All selected scripts were already completed; nothing to run.\n")
            for item in skipped_completed:
                log.write(f"Skipped completed script: {item.get('title')} ({item.get('id')})\n".encode())
            log.write(f"\nGroup finished: {now()}\nExit code: 0\n".encode())
        run["exitCode"] = 0
        run["finishedAt"] = now()
        run["status"] = "done"
        save_run(run)
        return run

    def run_chunk(chunk, wave_index: int, chunk_index: int, log):
        processes = []
        for item, script in chunk:
            target = item["target"]
            title = item["title"]
            log.write(f"\n--- [wave {wave_index} chunk {chunk_index}] START {title} ---\nTarget: {target}\nStarted: {now()}\nLocks: {', '.join(sorted(item_resource_locks(item))) or 'none'}\n\n".encode())
            log.flush()
            update_step_status(target, "running", title)
            update_script_status(target, "running", title)
            proc = subprocess.Popen(command_for_target(target, script), stdout=log, stderr=subprocess.STDOUT, cwd=str(AGENT), env=run_environment())
            processes.append((item, proc))
        results = []
        for item, proc in processes:
            with lock:
                running_processes[run_id] = proc
            code = proc.wait()
            with lock:
                running_processes.pop(run_id, None)
            if run_completed_successfully(code):
                status = "done"
            elif item.get("stopOnFailure", True):
                status = "failed"
            else:
                status = "warn"
            update_step_status(item["target"], status, item["title"])
            update_script_status(item["target"], status, item["title"])
            log.write(f"\n--- [wave {wave_index}] FINISH {item['title']} ---\nFinished: {now()}\nExit code: {code}\n".encode())
            log.flush()
            results.append((item, code))
        return results

    def worker():
        final_code = 0
        reboot_requested = False
        with lock:
            active_run_ids.add(run_id)
        try:
            with log_path.open("ab") as log:
                log.write(f"Homelabv4 parallel group run {run_id}\nGroup: {run['title']}\nStarted: {now()}\nMax parallel: {max_parallel}\n\n".encode())
                if skipped_completed:
                    for item in skipped_completed:
                        log.write(f"Skipped completed script: {item.get('title')} ({item.get('id')})\n".encode())
                    log.write(b"\n")
                for wave_index, wave in enumerate(prepared_waves, start=1):
                    if run_status(run_id) == "cancelled":
                        final_code = -15
                        log.write(b"\nStopping parallel group because the run was cancelled.\n")
                        break
                    log.write(f"\n=== Parallel wave {wave_index}/{len(prepared_waves)} ({len(wave)} scripts) ===\n".encode())
                    pending = list(wave)
                    chunk_index = 1
                    while pending:
                        chunk = []
                        active_locks: set[str] = set()
                        remaining = []
                        for item_script in pending:
                            item, _script = item_script
                            locks = item_resource_locks(item)
                            if len(chunk) < max_parallel and active_locks.isdisjoint(locks):
                                chunk.append(item_script)
                                active_locks.update(locks)
                            else:
                                remaining.append(item_script)
                        if not chunk:
                            chunk = [pending[0]]
                            remaining = pending[1:]
                        pending = remaining
                        results = run_chunk(chunk, wave_index, chunk_index, log)
                        chunk_index += 1
                        for item, code in results:
                            if code == REBOOT_REQUESTED_EXIT_CODE:
                                final_code = 0
                                reboot_requested = True
                                run["rebootRequested"] = True
                                run["resumeGroupId"] = "quick-install"
                                save_run(run)
                                log.write(b"\nStopping parallel group because this step scheduled a Proxmox reboot. Reconnect after reboot and run Hizli Kur.\n")
                                pending = []
                                break
                            if code != 0 and item.get("stopOnFailure", True):
                                final_code = code
                                log.write(b"\nStopping parallel group because a critical script failed.\n")
                                pending = []
                                break
                        if final_code != 0 or reboot_requested:
                            break
                    if final_code != 0 or reboot_requested:
                        break
                log.write(f"\nGroup finished: {now()}\nExit code: {final_code}\n".encode())
        except Exception as exc:
            final_code = 1
            append_run_log(run, f"\nAGENT_WORKER_ERROR: {exc}\n{traceback.format_exc()}\n")
        finally:
            with lock:
                running_processes.pop(run_id, None)
                active_run_ids.discard(run_id)
        if run_status(run_id) == "cancelled":
            return
        run["exitCode"] = final_code
        run["finishedAt"] = now()
        run["status"] = "done" if final_code == 0 else "failed"
        if reboot_requested:
            run["rebootRequested"] = True
            run["resumeGroupId"] = "quick-install"
        save_run(run)

    threading.Thread(target=worker, daemon=True).start()
    return run


def spawn_script_group(group_id: str):
    group = script_group_by_id(group_id)
    if not group:
        raise ValueError(f"script group not found: {group_id}")
    if group.get("requiresStabilityGate"):
        ensure_stability_gate_allows_parallel()
    if group.get("parallel"):
        return spawn_parallel_script_group(group)
    return spawn_script_sequence(group_id, group["title"], group.get("itemIds", []), bool(group.get("skipCompleted", False)))


def spawn_custom_script_group(item_ids: list[str], title: str | None = None):
    if not isinstance(item_ids, list) or not all(isinstance(item_id, str) for item_id in item_ids):
        raise ValueError("itemIds must be an array of script ids")
    safe_title = (title or "Custom VM script run").strip() or "Custom VM script run"
    return spawn_script_sequence(f"custom:{uuid.uuid4()}", safe_title, item_ids)


def command_result(args: list[str], timeout: int = 12) -> tuple[int, str]:
    try:
        result = subprocess.run(args, stderr=subprocess.STDOUT, stdout=subprocess.PIPE, timeout=timeout, text=True)
        return result.returncode, result.stdout
    except Exception as exc:
        return 1, str(exc)


def command_output(args: list[str], timeout: int = 12) -> str:
    return command_result(args, timeout)[1]


def hardware_inventory():
    return {
        "collectedAt": now(),
        "lsblk": command_output(["bash", "-lc", "lsblk -o NAME,SIZE,TYPE,MODEL,SERIAL,TRAN,FSTYPE,MOUNTPOINTS 2>/dev/null || true"]),
        "nvme": command_output(["bash", "-lc", "nvme list 2>/dev/null || true"]),
        "pci": command_output(["bash", "-lc", "lspci -Dnn 2>/dev/null | grep -Ei 'vga|3d|display|nvidia|intel|jmicron|jmb|jms|sata|ahci' || true"]),
        "storage": command_output(["bash", "-lc", "pvesm status 2>/dev/null || true; echo; zpool list 2>/dev/null || true"]),
        "vmResources": command_output(["bash", "-lc", "for vmid in 101 102 103 104 105 106 107 110; do if qm status \"$vmid\" >/dev/null 2>&1; then echo \"VM $vmid\"; qm config \"$vmid\" | awk '/^(name|memory|balloon|cores):/ {print}'; echo; fi; done"]),
    }


def support_bundles():
    items = []
    seen = set()
    for pattern in ("homelabv4-support-*.tar.gz", "homelab-support-*.tar.gz"):
        for bundle in Path("/root").glob(pattern):
            if str(bundle) in seen or not bundle.is_file():
                continue
            seen.add(str(bundle))
            stat = bundle.stat()
            items.append(
                {
                    "path": str(bundle),
                    "fileName": bundle.name,
                    "sizeBytes": stat.st_size,
                    "modifiedAt": dt.datetime.fromtimestamp(stat.st_mtime, dt.timezone.utc).isoformat(),
                }
            )
    return sorted(items, key=lambda item: item["modifiedAt"], reverse=True)


LOG_LEVEL_PATTERNS = {
    "error": re.compile(r"(?i)\b(error|failed|fatal|exception|traceback|denied|cannot|unable|not found|exit code:\s*[1-9]|failed_warning|pack_failed)\b"),
    "warning": re.compile(r"(?i)\b(warn|warning|advisory|timeout|deprecated|skipped|needs attention|retry)\b"),
}


def service_log_catalog() -> list[dict]:
    services = [
        {
            "id": "all",
            "title": "All services",
            "category": "all",
        }
    ]
    seen = {"all"}
    for item in script_items():
        category = str(item.get("category", "service"))
        if category == "install":
            continue
        service = {
            "id": str(item.get("id")),
            "title": str(item.get("title") or item.get("id")),
            "category": category,
            "target": item.get("target"),
            "vmId": item.get("vmId"),
            "component": item.get("component"),
        }
        if service["id"] in seen:
            continue
        seen.add(service["id"])
        services.append(service)
    services[1:] = sorted(services[1:], key=lambda item: (str(item.get("category")), str(item.get("title")).lower()))
    return services


def run_matches_service(run: dict, service_id: str) -> bool:
    if service_id in ("", "all"):
        return True
    item = script_item_by_target(str(run.get("target", "")))
    if item and item.get("id") == service_id:
        return True
    service = next((entry for entry in service_log_catalog() if entry.get("id") == service_id), None)
    if not service:
        return False
    tokens = {
        token
        for value in (service.get("id"), service.get("title"), service.get("target"), service.get("component"))
        for token in re.findall(r"[a-z0-9]+", str(value).lower())
        if len(token) >= 3
    }
    haystack = " ".join(str(run.get(key, "")) for key in ("title", "target", "logPath")).lower()
    if item:
        haystack += " " + " ".join(str(item.get(key, "")) for key in ("id", "title", "target", "component")).lower()
        haystack += " " + " ".join(str(tag) for tag in item.get("tags", [])).lower()
    return bool(tokens and any(token in haystack for token in tokens))


def read_log_text_tail(path: Path, max_bytes: int = 512000) -> str:
    try:
        with path.open("rb") as handle:
            handle.seek(0, os.SEEK_END)
            size = handle.tell()
            handle.seek(max(0, size - max_bytes))
            data = handle.read()
        return data.decode("utf-8", errors="replace")
    except Exception as exc:
        return f"[log read failed: {path}: {exc}]"


def filter_log_lines(text: str, level: str) -> list[str]:
    lines = text.replace("\r", "\n").splitlines()
    if level == "all":
        return lines
    error_re = LOG_LEVEL_PATTERNS["error"]
    warning_re = LOG_LEVEL_PATTERNS["warning"]
    if level == "error":
        return [line for line in lines if error_re.search(line)]
    if level == "warning":
        return [line for line in lines if warning_re.search(line) and not error_re.search(line)]
    if level == "info":
        return [line for line in lines if line.strip() and not error_re.search(line) and not warning_re.search(line)]
    return lines


def service_logs(service_id: str = "all", level: str = "all", max_lines: int = 1200) -> dict:
    if level not in {"all", "info", "warning", "error"}:
        level = "all"
    selected_service = service_id or "all"
    services = service_log_catalog()
    service_ids = {service.get("id") for service in services}
    if selected_service not in service_ids:
        selected_service = "all"

    selected_runs = [run for run in runs() if run_matches_service(run, selected_service)]
    selected_runs.sort(key=lambda run: str(run.get("startedAt", "")), reverse=True)
    files: list[str] = []
    output_lines: list[str] = []
    for run in selected_runs[:80]:
        log_path = Path(str(run.get("logPath", "")))
        if not log_path.exists():
            continue
        files.append(str(log_path))
        text = read_log_text_tail(log_path)
        matched_lines = filter_log_lines(text, level)
        if not matched_lines:
            continue
        output_lines.append(f"===== {run.get('title') or run.get('target')} | {run.get('status')} | {log_path} =====")
        output_lines.extend(matched_lines)

    if len(output_lines) > max_lines:
        output_lines = output_lines[-max_lines:]
    return {
        "checkedAt": now(),
        "services": services,
        "selectedService": selected_service,
        "level": level,
        "files": files,
        "text": "\n".join(output_lines),
        "lineCount": len(output_lines),
    }


def export_service_logs(service_id: str = "all", level: str = "all", all_logs: bool = False) -> dict:
    effective_service = "all" if all_logs else (service_id or "all")
    effective_level = "all" if all_logs else (level or "all")
    data = service_logs(effective_service, effective_level, max_lines=100000)
    timestamp = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%d-%H%M%S")
    safe_service = re.sub(r"[^A-Za-z0-9_.-]+", "-", effective_service)[:80] or "all"
    safe_level = re.sub(r"[^A-Za-z0-9_.-]+", "-", effective_level)[:24] or "all"
    output_path = Path("/root") / f"homelabv4-service-logs-{safe_service}-{safe_level}-{timestamp}.txt"
    header = [
        "Homelabv4 Service Logs Export",
        f"Exported: {now()}",
        f"Service: {data['selectedService']}",
        f"Level: {data['level']}",
        f"Files: {len(data['files'])}",
        "",
    ]
    output_path.write_text("\n".join(header) + data.get("text", ""), encoding="utf-8")
    stat = output_path.stat()
    return {
        "ok": True,
        "path": str(output_path),
        "fileName": output_path.name,
        "sizeBytes": stat.st_size,
        "exportedAt": now(),
    }


VM_DEFAULT_IPS = {
    101: "192.168.50.101",
    102: "192.168.50.102",
    103: "192.168.50.103",
    104: "192.168.50.104",
    105: "192.168.50.105",
    106: "192.168.50.106",
    107: "192.168.50.107",
    110: "192.168.50.110",
}

UBUNTU_VM_UPDATE_TARGETS = [
    {"id": "vm102-system", "vmId": 102, "title": "VM102 Ubuntu packages", "scriptId": "update.vm102_system"},
    {"id": "vm103-system", "vmId": 103, "title": "VM103 Ubuntu packages", "scriptId": "update.vm103_system"},
    {"id": "vm104-system", "vmId": 104, "title": "VM104 Ubuntu packages", "scriptId": "update.vm104_system"},
    {"id": "vm105-system", "vmId": 105, "title": "VM105 Ubuntu packages", "scriptId": "update.vm105_system"},
    {"id": "vm106-system", "vmId": 106, "title": "VM106 Ubuntu packages", "scriptId": "update.vm106_system"},
    {"id": "vm107-system", "vmId": 107, "title": "VM107 Ubuntu packages", "scriptId": "update.vm107_system"},
    {"id": "vm110-system", "vmId": 110, "title": "VM110 PBS/Debian packages", "scriptId": "update.vm110_system"},
]

SERVICE_UPDATE_TARGETS = [
    {"id": "svc-qbittorrent", "title": "qBittorrent container", "vmId": 102, "containers": ["hb-qbittorrent"], "scriptId": "update.stack_arr"},
    {"id": "svc-prowlarr", "title": "Prowlarr container", "vmId": 102, "containers": ["hb-prowlarr"], "scriptId": "update.stack_arr"},
    {"id": "svc-sonarr", "title": "Sonarr container", "vmId": 102, "containers": ["hb-sonarr"], "scriptId": "update.stack_arr"},
    {"id": "svc-radarr", "title": "Radarr container", "vmId": 102, "containers": ["hb-radarr"], "scriptId": "update.stack_arr"},
    {"id": "svc-bazarr", "title": "Bazarr container", "vmId": 102, "containers": ["hb-bazarr"], "scriptId": "update.stack_arr"},
    {"id": "svc-flaresolverr", "title": "FlareSolverr container", "vmId": 102, "containers": ["hb-flaresolverr"], "scriptId": "update.stack_arr"},
    {"id": "svc-bacneyplus", "title": "Bacneyplus / Seerr container", "vmId": 102, "containers": ["hb-seerr"], "scriptId": "update.stack_seerr"},
    {"id": "svc-bacstatus", "title": "BacStatus / Uptime Kuma container", "vmId": 103, "containers": ["hb-uptime-kuma"], "scriptId": "update.stack_uptime_kuma"},
    {"id": "svc-cloudflared", "title": "Cloudflared service", "vmId": 103, "systemd": "cloudflared", "scriptId": "service.cloudflared"},
    {"id": "svc-nextcloud", "title": "Nextcloud container", "vmId": 104, "containers": ["hb-nextcloud"], "scriptId": "update.stack_nextcloud"},
    {"id": "svc-homeassistant", "title": "Home Assistant container", "vmId": 105, "containers": ["hb-homeassistant"], "scriptId": "update.stack_homeassistant"},
    {"id": "svc-jellyfin", "title": "Bacsflix / Jellyfin container", "vmId": 106, "containers": ["hb-jellyfin"], "scriptId": "update.stack_jellyfin"},
    {"id": "svc-bacphotos", "title": "BacPhotos / Immich container", "vmId": 106, "containers": ["hb-immich-server"], "scriptId": "update.stack_immich"},
    {"id": "svc-openwebui", "title": "OpenWebUI container", "vmId": 106, "containers": ["hb-openwebui"], "scriptId": "update.stack_ollama"},
    {"id": "svc-ollama", "title": "Ollama container", "vmId": 106, "containers": ["hb-ollama"], "scriptId": "update.stack_ollama"},
    {"id": "svc-lidarr", "title": "BacMusic / Lidarr container", "vmId": 106, "containers": ["hb-lidarr"], "scriptId": "update.stack_lidarr"},
    {"id": "svc-chia", "title": "Chia farmer services", "vmId": 107, "systemd": "chia-farmer", "scriptId": "service.chia_diagnose_start"},
    {"id": "svc-pbs", "title": "PBS service", "vmId": 110, "systemd": "proxmox-backup-proxy", "scriptId": "update.vm110_system"},
    {"id": "maintenance-ollama-models", "title": "Installed Ollama models", "vmId": 106, "scriptId": "maintenance.ollama_update_installed", "manual": "ollama pull for every installed model"},
]

UPDATE_SCRIPT_IDS = {
    "install.proxmox_update",
    "maintenance.ollama_update_installed",
    *(target["scriptId"] for target in UBUNTU_VM_UPDATE_TARGETS),
    *(target["scriptId"] for target in SERVICE_UPDATE_TARGETS),
}


def check_proxmox_update_summary() -> tuple[str, str, bool, str]:
    output = command_output(["bash", "-lc", "apt list --upgradable 2>/dev/null | tail -n +2 | head -n 20 || true"], timeout=18)
    lines = [line for line in output.splitlines() if line.strip()]
    if not lines:
        return ("apt: current", "no apt upgrades", False, "No Proxmox apt upgrades reported by apt list --upgradable.")
    return ("apt packages", f"{len(lines)} package(s) available", True, "\n".join(lines[:20]))


def vm_ip(vm_id: int) -> str:
    return os.environ.get(f"VM{vm_id}_IP", VM_DEFAULT_IPS.get(vm_id, f"192.168.50.{vm_id}"))


def extract_last_json(text: str) -> dict:
    for line in reversed(text.splitlines()):
        candidate = line.strip()
        if not candidate.startswith("{") or not candidate.endswith("}"):
            continue
        try:
            parsed = json.loads(candidate)
            if isinstance(parsed, dict):
                return parsed
        except Exception:
            continue
    raise ValueError("no JSON object found in command output")


VM_UPDATE_SNAPSHOT_SCRIPT = r'''
set -Eeuo pipefail
python3 - <<'PY'
import json
import os
import re
import shlex
import subprocess

def run(cmd, timeout=10):
    try:
        result = subprocess.run(cmd, shell=True, text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=timeout)
        return result.returncode, result.stdout.strip()
    except Exception as exc:
        return 124, str(exc)

def first_line(text):
    for line in str(text or "").splitlines():
        if line.strip():
            return line.strip()
    return ""

def apt_updates():
    code, output = run("apt list --upgradable 2>/dev/null | tail -n +2", 18)
    lines = [line for line in output.splitlines() if line.strip()]
    return {"count": len(lines), "sample": lines[:12]}

def repo_digest_hash(digest):
    if "@" in digest:
        return digest.split("@", 1)[1]
    return digest

def remote_manifest_digest(image):
    if not image or "@sha256:" in image or image.startswith("sha256:"):
        return ""
    quoted = shlex.quote(image)
    code, output = run(f"timeout 12 docker manifest inspect {quoted}", 15)
    if code != 0 or not output:
        return ""
    try:
        data = json.loads(output)
    except Exception:
        return ""
    if isinstance(data, dict) and data.get("manifests"):
        candidates = data.get("manifests") or []
        for item in candidates:
            platform = item.get("platform") or {}
            if platform.get("os") == "linux" and platform.get("architecture") == "amd64":
                return item.get("digest") or ""
        return candidates[0].get("digest") if candidates else ""
    descriptor = data.get("Descriptor") if isinstance(data, dict) else None
    if isinstance(descriptor, dict):
        return descriptor.get("digest") or ""
    return ""

def container_version(name):
    probes = {
        "hb-nextcloud": "docker exec hb-nextcloud php occ status --no-warnings 2>/dev/null | awk -F': ' '/version:/ {print $2; exit}'",
        "hb-jellyfin": "docker exec hb-jellyfin /jellyfin/jellyfin --version 2>/dev/null | head -n1",
        "hb-uptime-kuma": "docker exec hb-uptime-kuma node -e \"console.log(require('/app/package.json').version)\" 2>/dev/null",
        "hb-homeassistant": "docker exec hb-homeassistant python3 -m homeassistant --version 2>/dev/null | head -n1",
        "hb-lidarr": "docker exec hb-lidarr /app/lidarr/bin/Lidarr --version 2>/dev/null | head -n1",
        "hb-sonarr": "docker exec hb-sonarr /app/sonarr/bin/Sonarr --version 2>/dev/null | head -n1",
        "hb-radarr": "docker exec hb-radarr /app/radarr/bin/Radarr --version 2>/dev/null | head -n1",
        "hb-prowlarr": "docker exec hb-prowlarr /app/prowlarr/bin/Prowlarr --version 2>/dev/null | head -n1",
        "hb-bazarr": "docker exec hb-bazarr python3 - <<'PYV' 2>/dev/null\nimport bazarr, sys\nprint(getattr(bazarr, '__version__', ''))\nPYV",
        "hb-openwebui": "docker exec hb-openwebui sh -lc \"python - <<'PYV' 2>/dev/null\nimport importlib.metadata\nprint(importlib.metadata.version('open-webui'))\nPYV\"",
        "hb-ollama": "docker exec hb-ollama ollama --version 2>/dev/null | head -n1",
        "hb-seerr": "docker exec hb-seerr node -e \"const fs=require('fs'); for (const p of ['/app/package.json','/usr/src/app/package.json']) if (fs.existsSync(p)) { console.log(require(p).version); break; }\" 2>/dev/null",
    }
    cmd = probes.get(name)
    if not cmd:
        return ""
    return first_line(run(cmd, 8)[1])

def docker_containers():
    code, output = run("docker ps -a --format '{{json .}}'", 10)
    if code != 0:
        return {}
    containers = {}
    for line in output.splitlines():
        try:
            row = json.loads(line)
        except Exception:
            continue
        name = row.get("Names") or row.get("Name") or ""
        if not name:
            continue
        image = row.get("Image") or ""
        inspect_code, inspect_output = run(
            "docker inspect "
            "--format '{{.Config.Image}}\\t{{join .RepoDigests \",\"}}\\t{{index .Config.Labels \"org.opencontainers.image.version\"}}\\t{{index .Config.Labels \"org.opencontainers.image.revision\"}}' "
            + shlex.quote(name),
            10,
        )
        config_image, local_digests, label_version, label_revision = (inspect_output.split("\t") + ["", "", "", ""])[:4]
        effective_image = config_image or image
        remote_digest = remote_manifest_digest(effective_image)
        local_hashes = [repo_digest_hash(item.strip()) for item in local_digests.split(",") if item.strip()]
        remote_hash = repo_digest_hash(remote_digest)
        update_available = bool(remote_hash and local_hashes and remote_hash not in local_hashes)
        containers[name] = {
            "name": name,
            "image": effective_image,
            "status": row.get("Status") or "",
            "labelVersion": label_version or "",
            "labelRevision": label_revision[:12] if label_revision else "",
            "appVersion": container_version(name),
            "localDigest": local_hashes[0] if local_hashes else "",
            "remoteDigest": remote_hash,
            "updateAvailable": update_available,
        }
    return containers

def systemd_status(unit):
    code, active = run("systemctl is-active " + shlex.quote(unit), 5)
    code, version = run("command -v cloudflared >/dev/null 2>&1 && cloudflared --version 2>/dev/null | head -n1 || true", 5)
    return {"active": first_line(active), "version": first_line(version)}

code, os_name = run(". /etc/os-release 2>/dev/null; printf '%s' \"${PRETTY_NAME:-unknown}\"", 5)
code, kernel = run("uname -r", 5)
apt = apt_updates()
payload = {
    "ok": True,
    "os": first_line(os_name) or "unknown",
    "kernel": first_line(kernel),
    "apt": apt,
    "containers": docker_containers(),
    "systemd": {
        "cloudflared": systemd_status("cloudflared"),
        "chia-farmer": {"active": first_line(run("systemctl is-active chia-farmer chia_full_node chia_farmer 2>/dev/null | head -n1 || true", 5)[1]), "version": first_line(run("command -v chia >/dev/null 2>&1 && chia version 2>/dev/null || true", 5)[1])},
        "proxmox-backup-proxy": {"active": first_line(run("systemctl is-active proxmox-backup-proxy 2>/dev/null || true", 5)[1]), "version": first_line(run("proxmox-backup-manager versions 2>/dev/null | head -n1 || true", 8)[1])},
    },
}
print(json.dumps(payload, separators=(",", ":")))
PY
'''


def remote_vm_command(vm_id: int, remote_script: str, timeout: int = 60) -> tuple[bool, str]:
    ip = vm_ip(vm_id)
    shell = f"""
set -Eeuo pipefail
for env_file in /root/homelab-secrets/global.env /root/homelab-secrets/users.env /root/homelab-secrets/truenas-login.env; do
  [ -f "$env_file" ] && . "$env_file" || true
done
user="${{HOMELAB_ADMIN_USER:-${{BACMASTER_USER:-bacmaster}}}}"
pass="${{HOMELAB_ADMIN_PASS:-${{BACMASTER_PASS:-${{SSH_PASS:-}}}}}}"
ip={shlex.quote(ip)}
opts="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=7 -o ServerAliveInterval=5 -o ServerAliveCountMax=1"
if [ -n "$pass" ] && command -v sshpass >/dev/null 2>&1; then
  sshpass -p "$pass" ssh $opts "$user@$ip" 'bash -s' <<'HOMELAB_REMOTE_SCRIPT'
{remote_script}
HOMELAB_REMOTE_SCRIPT
else
  ssh $opts "$user@$ip" 'bash -s' <<'HOMELAB_REMOTE_SCRIPT'
{remote_script}
HOMELAB_REMOTE_SCRIPT
fi
"""
    code, output = command_result(["bash", "-lc", shell], timeout=timeout)
    return code == 0, output


def vm_update_snapshot(vm_id: int) -> dict:
    ok, output = remote_vm_command(vm_id, VM_UPDATE_SNAPSHOT_SCRIPT, timeout=75)
    if not ok:
        return {"ok": False, "error": output.strip()[-800:] or "SSH update check failed"}
    try:
        data = extract_last_json(output)
        data["ok"] = True
        return data
    except Exception as exc:
        return {"ok": False, "error": f"{exc}: {output.strip()[-800:]}"}


def script_exists(script_id: str | None) -> bool:
    return bool(script_id and script_item_by_id(script_id))


def service_current_label(container: dict) -> str:
    version = container.get("appVersion") or container.get("labelVersion") or ""
    image = container.get("image") or "unknown image"
    digest = container.get("localDigest") or ""
    suffix = f" / {digest[:18]}" if digest else ""
    return f"{version or image}{suffix}"


def service_update_row(target: dict, snapshot: dict, checked_at: str) -> dict:
    script_id = target.get("scriptId")
    base = {
        "id": target["id"],
        "title": target["title"],
        "category": "service",
        "vmId": target.get("vmId"),
        "scriptId": script_id if script_exists(script_id) else None,
        "checkedAt": checked_at,
    }
    if target.get("manual"):
        return {
            **base,
            "currentVersion": "installed models",
            "availableVersion": target["manual"],
            "updateAvailable": script_exists(script_id),
            "status": "available" if script_exists(script_id) else "unknown",
            "detail": "Runs Ollama pull for every model already installed in hb-ollama.",
        }
    if not snapshot.get("ok"):
        return {
            **base,
            "currentVersion": "unreachable",
            "availableVersion": "not checked",
            "updateAvailable": False,
            "status": "check-failed",
            "detail": snapshot.get("error", "VM update snapshot failed"),
        }
    if target.get("systemd"):
        unit = str(target["systemd"])
        info = (snapshot.get("systemd") or {}).get(unit, {})
        current = info.get("version") or f"systemd: {info.get('active') or 'unknown'}"
        return {
            **base,
            "currentVersion": current,
            "availableVersion": "covered by VM package check",
            "updateAvailable": False,
            "status": "current" if info.get("active") == "active" else "unknown",
            "detail": f"{unit}: {info.get('active') or 'unknown'}",
        }
    containers = snapshot.get("containers") or {}
    requested = [containers.get(name) for name in target.get("containers", [])]
    present = [item for item in requested if item]
    missing = [name for name, item in zip(target.get("containers", []), requested) if not item]
    if not present:
        return {
            **base,
            "currentVersion": "not installed",
            "availableVersion": "not checked",
            "updateAvailable": False,
            "status": "missing",
            "detail": f"Missing container(s): {', '.join(missing)}",
        }
    updates = [item for item in present if item.get("updateAvailable")]
    all_checked = all(item.get("remoteDigest") and item.get("localDigest") for item in present)
    current = ", ".join(f"{item['name']}: {service_current_label(item)}" for item in present)
    if updates:
        available = "new container image digest available"
        status = "available"
    elif all_checked:
        available = "current image digest"
        status = "current"
    else:
        available = "registry digest unavailable"
        status = "unknown"
    detail_parts = []
    for item in present:
        local_short = str(item.get("localDigest") or "")[:18] or "no-local-digest"
        remote_short = str(item.get("remoteDigest") or "")[:18] or "no-remote-digest"
        detail_parts.append(f"{item['name']} {item.get('status')}; local {local_short}; remote {remote_short}")
    if missing:
        detail_parts.append(f"Missing: {', '.join(missing)}")
    return {
        **base,
        "currentVersion": current,
        "availableVersion": available,
        "updateAvailable": bool(updates and script_exists(script_id)),
        "status": status,
        "detail": " | ".join(detail_parts),
    }


def service_updates() -> dict:
    checked_at = now()
    services: list[dict] = []
    current, available, has_update, detail = check_proxmox_update_summary()
    services.append(
        {
            "id": "proxmox-system",
            "title": "Proxmox system packages",
            "category": "system",
            "currentVersion": current,
            "availableVersion": available,
            "updateAvailable": has_update,
            "status": "available" if has_update else "current",
            "scriptId": "install.proxmox_update" if script_item_by_id("install.proxmox_update") else None,
            "checkedAt": checked_at,
            "detail": detail,
        }
    )

    snapshots: dict[int, dict] = {}
    for target in UBUNTU_VM_UPDATE_TARGETS:
        vm_id = int(target["vmId"])
        if vm_id not in snapshots:
            snapshots[vm_id] = vm_update_snapshot(vm_id)
        snapshot = snapshots[vm_id]
        script_id = str(target.get("scriptId", ""))
        if not snapshot.get("ok"):
            services.append(
                {
                    "id": target["id"],
                    "title": target["title"],
                    "category": "vm",
                    "vmId": vm_id,
                    "currentVersion": "unreachable",
                    "availableVersion": "not checked",
                    "updateAvailable": False,
                    "status": "check-failed",
                    "scriptId": script_id if script_exists(script_id) else None,
                    "checkedAt": checked_at,
                    "detail": snapshot.get("error", "VM SSH check failed"),
                }
            )
            continue
        apt = snapshot.get("apt") or {}
        count = int(apt.get("count") or 0)
        sample = apt.get("sample") or []
        services.append(
            {
                "id": target["id"],
                "title": target["title"],
                "category": "vm",
                "vmId": vm_id,
                "currentVersion": f"{snapshot.get('os', 'unknown')} / kernel {snapshot.get('kernel', 'unknown')}",
                "availableVersion": f"{count} apt package(s) available" if count else "apt current",
                "updateAvailable": bool(count and script_exists(script_id)),
                "status": "available" if count else "current",
                "scriptId": script_id if script_exists(script_id) else None,
                "checkedAt": checked_at,
                "detail": "\n".join(sample) if sample else "No apt upgrades reported inside VM.",
            }
        )

    for target in SERVICE_UPDATE_TARGETS:
        vm_id = target.get("vmId")
        snapshot = snapshots.get(int(vm_id)) if vm_id else {"ok": False, "error": "No VM id for service"}
        services.append(service_update_row(target, snapshot or {"ok": False, "error": "VM snapshot missing"}, checked_at))

    available_count = sum(1 for item in services if item.get("updateAvailable"))
    failed_count = sum(1 for item in services if item.get("status") == "check-failed")
    return {
        "checkedAt": checked_at,
        "services": services,
        "summary": {"total": len(services), "available": available_count, "failed": failed_count},
    }


def spawn_service_update_run(service_ids: list[str]) -> dict:
    if not isinstance(service_ids, list) or not service_ids:
        raise ValueError("serviceIds must include at least one service id")
    updates = service_updates()
    by_id = {item.get("id"): item for item in updates.get("services", [])}
    script_ids = []
    for service_id in service_ids:
        info = by_id.get(service_id)
        script_id = info.get("scriptId") if info else None
        if info and info.get("updateAvailable") and script_id and script_item_by_id(str(script_id)):
            script_ids.append(str(script_id))
    deduped = []
    for script_id in script_ids:
        if script_id not in deduped:
            deduped.append(script_id)
    if not deduped:
        raise ValueError("selected services do not have runnable update scripts")
    if len(deduped) == 1:
        return spawn_script_item(deduped[0])
    return spawn_custom_script_group(deduped, "Update selected services")


class Handler(BaseHTTPRequestHandler):
    server_version = "Homelabv4Agent/0.1"

    def _body(self):
        length = int(self.headers.get("Content-Length", "0"))
        if length <= 0:
            return {}
        return json.loads(self.rfile.read(length).decode("utf-8"))

    def _json(self, data, status=200):
        raw = json.dumps(data, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _error(self, exc: Exception, status=500):
        self._json({"error": str(exc)}, status)

    def do_GET(self):
        try:
            parsed = urlparse(self.path)
            path = parsed.path
            query = parse_qs(parsed.query)
            if path == "/api/v1/health":
                self._json(
                    {
                        "ok": True,
                        "version": agent_version(),
                        "hostname": socket.gethostname(),
                        "uptimeSeconds": int(time.time() - STARTED),
                        "stateDir": str(STATE),
                        "payloadManifest": payload_manifest(),
                    }
                )
            elif path == "/api/v1/payload":
                manifest = payload_manifest()
                filesystem_payload = payload_hash()
                self._json(
                    {
                        "version": manifest.get("version", agent_version()),
                        "agentRoot": str(AGENT),
                        "manifest": manifest,
                        "payloadHash": manifest.get("payloadHash", filesystem_payload.get("payloadHash", "")),
                        "fileCount": manifest.get("fileCount", filesystem_payload.get("fileCount", 0)),
                        "byteCount": manifest.get("byteCount", filesystem_payload.get("byteCount", 0)),
                        "calculatedAt": manifest.get("calculatedAt"),
                        "filesystem": filesystem_payload,
                    }
                )
            elif path == "/api/v1/manifest":
                self._json({"steps": guided_steps()})
            elif path == "/api/v1/state":
                reconcile_interrupted_runs()
                self._json(
                    {
                        "steps": read_json(STEPS_FILE, []),
                        "scripts": read_json(SCRIPT_STATES_FILE, []),
                        "runs": runs(),
                        "installProfile": read_json(INSTALL_PROFILE_FILE, {}),
                        "stabilityGate": stability_gate_status(),
                    }
                )
            elif path == "/api/v1/script-catalog":
                self._json(script_catalog())
            elif path == "/api/v1/inventory/hardware":
                self._json(hardware_inventory())
            elif path == "/api/v1/stability-gate":
                self._json(stability_gate_status())
            elif path == "/api/v1/ai/ollama/status":
                self._json(ai_ollama_status())
            elif path == "/api/v1/ai/ollama/library":
                self._json(ollama_catalog())
            elif path == "/api/v1/service-logs":
                self._json(
                    service_logs(
                        (query.get("service") or ["all"])[0],
                        (query.get("level") or ["all"])[0],
                    )
                )
            elif path in ("/api/v1/updates", "/api/v1/updates/check"):
                self._json(service_updates())
            elif path == "/api/v1/support/bundles":
                self._json({"bundles": support_bundles()})
            elif path == "/api/v1/branding/packs":
                self._json({"packs": branding_packs()})
            elif path.startswith("/api/v1/branding/packs/") and path.endswith("/status"):
                pack_id = path.split("/")[5]
                pack = next((item for item in branding_packs() if item["id"] == pack_id), None)
                if not pack:
                    self._error(ValueError("branding pack not found"), 404)
                    return
                self._json({"pack": pack, "target": pack["targets"]["status"]})
            elif path.startswith("/api/v1/runs/") and path.endswith("/logs"):
                run_id = path.split("/")[4]
                run = next((item for item in runs() if item["id"] == run_id), None)
                if not run:
                    self._error(ValueError("run not found"), 404)
                    return
                log_path = Path(run["logPath"])
                text = read_log_tail(log_path)
                self._json({"text": text})
            elif path.startswith("/api/v1/runs/"):
                run_id = path.split("/")[4]
                run = next((item for item in runs() if item["id"] == run_id), None)
                self._json(run or {"error": "run not found"}, 200 if run else 404)
            elif path == "/api/v1/runs":
                self._json({"runs": runs()})
            else:
                self._error(ValueError("not found"), 404)
        except Exception as exc:
            self._error(exc)

    def do_POST(self):
        try:
            path = urlparse(self.path).path
            if path == "/api/v1/runs":
                body = self._body()
                target = body.get("target")
                if not target:
                    self._error(ValueError("missing target"), 400)
                    return
                self._json(spawn_run(target))
            elif path == "/api/v1/script-catalog/runs":
                body = self._body()
                script_id = body.get("id")
                if not script_id:
                    self._error(ValueError("missing script id"), 400)
                    return
                self._json(spawn_script_item(script_id))
            elif path == "/api/v1/script-catalog/custom-runs":
                body = self._body()
                self._json(spawn_custom_script_group(body.get("itemIds", []), body.get("title")))
            elif path.startswith("/api/v1/script-catalog/groups/") and path.endswith("/run"):
                group_id = path.split("/")[5]
                self._json(spawn_script_group(group_id))
            elif path.startswith("/api/v1/runs/") and path.endswith("/cancel"):
                run_id = path.split("/")[4]
                proc = running_processes.get(run_id)
                if proc:
                    proc.terminate()
                    self._json({"ok": True})
                else:
                    self._json({"ok": False, "reason": "run is not active"})
            elif path == "/api/v1/install/reset":
                self._json(reset_install_state())
            elif path == "/api/v1/runs/clear":
                self._json(clear_runs_and_logs())
            elif path == "/api/v1/ai/ollama/repair-mount":
                self._json(spawn_run("tasks/repair/ollama-tank-models.sh", "Repair Tank Ollama Mount"))
            elif path == "/api/v1/ai/ollama/models/pull":
                self._json(spawn_ollama_pull(self._body()))
            elif path == "/api/v1/ai/ollama/models/update-installed":
                self._json(spawn_agent_script_run("tasks/ai/ollama-update-installed.sh", "Update installed Ollama models"))
            elif path == "/api/v1/service-logs/export":
                body = self._body()
                self._json(export_service_logs(body.get("service", "all"), body.get("level", "all"), bool(body.get("all"))))
            elif path == "/api/v1/updates/check":
                self._json(service_updates())
            elif path == "/api/v1/updates/run":
                body = self._body()
                self._json(spawn_service_update_run(body.get("serviceIds", [])))
            elif path.startswith("/api/v1/branding/packs/"):
                parts = path.split("/")
                pack_id = parts[5]
                action = parts[6] if len(parts) > 6 else ""
                pack = next((item for item in branding_packs() if item["id"] == pack_id), None)
                if not pack:
                    self._error(ValueError("branding pack not found"), 404)
                    return
                if action not in ("apply", "restore"):
                    self._error(ValueError("unsupported branding action"), 400)
                    return
                target = pack["targets"][action]
                self._json(spawn_run(target, f"{pack['displayName']} {action}"))
            elif path == "/api/v1/support-bundle":
                self._json(spawn_run("tasks/support/create-support-bundle.sh", "Support Bundle"))
            else:
                self._error(ValueError("not found"), 404)
        except Exception as exc:
            self._error(exc)

    def log_message(self, fmt, *args):
        return


def main():
    reconcile_interrupted_runs()
    host = "127.0.0.1"
    port = int(os.environ.get("HOMELABV4_AGENT_PORT", "48114"))
    server = ThreadingHTTPServer((host, port), Handler)
    print(f"Homelabv4 agent listening on http://{host}:{port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
