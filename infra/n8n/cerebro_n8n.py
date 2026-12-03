#!/usr/bin/env python3
"""CLI to back up, inspect, compare, publish, and restore the Cerebro n8n workflow."""

import argparse
import hashlib
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime
from pathlib import Path

# Environment name -> workflow ID
WORKFLOWS = {
    "staging": "U52y1kSNvhgxvWeb",
    "produccion": "jEzlVLCLUaJhVwzs",
}

DEFAULT_BASE_URL = "https://automatizaciones-n8n.ttjgax.easypanel.host"
HTTP_TIMEOUT = 30
MIN_ESPERADO_LEN = 4
LOCAL_HOSTS = ("127.0.0.1", "localhost")


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Never follow redirects: urllib would resend the API key header to the new location."""

    def redirect_request(self, *args, **kwargs):
        return None


_OPENER = urllib.request.build_opener(_NoRedirect)


def check_esperado(value: str) -> None:
    """Refuse an empty or too-short guard prefix (an empty prefix matches everything)."""
    if len(value) < MIN_ESPERADO_LEN:
        print(f"REFUSED: --esperado needs at least {MIN_ESPERADO_LEN} characters", file=sys.stderr)
        sys.exit(2)


def get_base_url() -> str:
    """Return the n8n base URL from env var or default."""
    base = os.environ.get("CEREBRO_N8N_BASE", DEFAULT_BASE_URL).rstrip("/")
    host = urllib.parse.urlsplit(base).hostname
    if not base.startswith("https://") and host not in LOCAL_HOSTS:
        print("error: the n8n base URL must use https (plain http only for localhost)", file=sys.stderr)
        sys.exit(2)
    return base


def get_backups_dir() -> Path:
    """Return the backups directory path, creating it with parents if needed."""
    raw = os.environ.get(
        "CEREBRO_N8N_BACKUPS",
        str(Path.home() / "cerebro-fase1" / "respaldos-n8n"),
    )
    d = Path(raw)
    d.mkdir(parents=True, exist_ok=True)
    return d


def get_decisor_file() -> Path:
    """Return the path to the repo Decisor source file."""
    env_val = os.environ.get("CEREBRO_DECISOR_FILE")
    if env_val:
        return Path(env_val)
    # Default: repo root (two dirs above this script) / pruebas/decisor/decisor.jscode
    script_dir = Path(__file__).resolve().parent
    repo_root = script_dir.parent.parent
    return repo_root / "pruebas" / "decisor" / "decisor.jscode"


def load_api_key() -> str:
    """Read the n8n API key from ~/.n8n-api-key. Exit 1 if missing."""
    key_path = Path.home() / ".n8n-api-key"
    if not key_path.exists():
        print("error: API key file not found at ~/.n8n-api-key", file=sys.stderr)
        sys.exit(1)
    return key_path.read_text().strip()


def resolve_env(env_name: str) -> str:
    """Map environment name to workflow ID. Exit 2 for unknown names."""
    if env_name not in WORKFLOWS:
        print(
            f"error: unknown environment '{env_name}'; valid: {', '.join(sorted(WORKFLOWS))}",
            file=sys.stderr,
        )
        sys.exit(2)
    return WORKFLOWS[env_name]


def api_request(method: str, path: str, base_url: str, api_key: str, body=None) -> dict:
    """Perform an HTTP request to the n8n API and return parsed JSON.

    Never includes the API key in error messages or URLs.
    """
    url = f"{base_url}{path}"
    data = json.dumps(body).encode("utf-8") if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("X-N8N-API-KEY", api_key)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with _OPENER.open(req, timeout=HTTP_TIMEOUT) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        print(f"error: HTTP {exc.code} on {method} {path}", file=sys.stderr)
        sys.exit(1)
    except urllib.error.URLError as exc:
        print(f"error: connection failed: {exc.reason}", file=sys.stderr)
        sys.exit(1)
    except (ValueError, TimeoutError) as exc:
        print(f"error: bad or slow response on {method} {path}: {type(exc).__name__}", file=sys.stderr)
        sys.exit(1)


def find_decisor_node(workflow: dict) -> dict:
    """Return the single node named 'Decisor'. Exit 1 if not exactly one."""
    matches = [n for n in workflow.get("nodes", []) if n.get("name") == "Decisor"]
    if len(matches) != 1:
        print(
            f"error: expected exactly one 'Decisor' node, found {len(matches)}",
            file=sys.stderr,
        )
        sys.exit(1)
    return matches[0]


def find_node(workflow: dict, name: str) -> dict:
    """Return the single node with this name. Exit 1 if not exactly one."""
    matches = [n for n in workflow.get("nodes", []) if n.get("name") == name]
    if len(matches) != 1:
        print(
            f"error: expected exactly one '{name}' node, found {len(matches)}",
            file=sys.stderr,
        )
        sys.exit(1)
    return matches[0]


class MarkerError(Exception):
    """A marked block is missing, duplicated or malformed."""


def marker_bounds(code: str, marker: str) -> tuple[int, int]:
    """Return the offsets of the text strictly between the two marker comments.

    The markers are ``// <marker>`` and ``// </marker>``. The text between them is
    the only part a publish may rewrite, so any ambiguity is a refusal.
    """
    open_marker = f"// <{marker}>"
    close_marker = f"// </{marker}>"
    n_open = code.count(open_marker)
    n_close = code.count(close_marker)
    if n_open == 0 or n_close == 0:
        raise MarkerError(
            f"marker '{marker}' is missing (open={n_open}, close={n_close})"
        )
    if n_open > 1 or n_close > 1:
        raise MarkerError(
            f"marker '{marker}' is duplicated (open={n_open}, close={n_close})"
        )
    start = code.index(open_marker) + len(open_marker)
    end = code.index(close_marker)
    if start > end:
        raise MarkerError(f"marker '{marker}' closes before it opens")
    return start, end


def replace_marker_block(code: str, marker: str, body: str) -> str:
    """Replace only the text between the marker comments, keeping both markers."""
    start, end = marker_bounds(code, marker)
    inner = "\n" + body.strip("\n") + "\n"
    return code[:start] + inner + code[end:]


def md5_text(text: str) -> str:
    """Return the md5 hex digest of a UTF-8 string."""
    return hashlib.md5(text.encode("utf-8")).hexdigest()


def write_backup(workflow: dict, env_name: str, backups_dir: Path) -> Path:
    """Write a workflow as a timestamped JSON backup. Returns the file path."""
    wid = workflow["id"]
    vid = workflow["versionId"]
    ts = datetime.now().strftime("%Y%m%d-%H%M%S")
    filename = f"{env_name}-{wid}-{vid}-{ts}.json"
    path = backups_dir / filename
    # Backups contain prompts and credential ids: owner-only, never overwrite an existing file.
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(workflow, fh, indent=1, ensure_ascii=False)
    return path


def node_fingerprint(node: dict) -> str:
    """Compute the 8-char md5 fingerprint used for node comparison."""
    params = node.get("parameters", {})
    ntype = node.get("type", "")
    if ntype == "n8n-nodes-base.code":
        return md5_text(params.get("jsCode", ""))[:8]
    if ntype == "n8n-nodes-base.postgres":
        return md5_text(params.get("query", ""))[:8]
    canonical = json.dumps(params, sort_keys=True)
    return md5_text(canonical)[:8]


# --- Prompt / tool coherence -------------------------------------------------
# 2026-11-30: eleven tool nodes were disconnected from the agent and the system
# message kept naming them. n8n drops a tool call it cannot resolve, so the model
# retried the same prompt until maxIterations (12) failed the execution. A prompt
# may only name tools that are connected to the agent.

AGENT_NODE_NAME = "Agente Remesas"
CALL_RE = re.compile(r"(?<![\w.$-])([a-z][a-z_0-9]{2,})\(")
BULLET_RE = re.compile(r"^\s*-\s+([a-z][a-z_0-9]*):", re.MULTILINE)
ANNOTATION_RE = re.compile(r"##\s+([a-z][a-z_0-9]*_[a-z_0-9_]*)", re.MULTILINE)
# The bullet list of tools lives in one section only; "- Palabra: ..." is ordinary prose elsewhere.
TOOL_LIST_SECTION_RE = re.compile(r"^## REGISTRAR DATOS\s*$(.*?)(?=^## )", re.MULTILINE | re.DOTALL)


def connected_tool_names(workflow: dict) -> set:
    """Tool nodes wired into the agent with an ai_tool edge."""
    names = set()
    for source, conns in (workflow.get("connections") or {}).items():
        for ctype, groups in conns.items():
            if ctype != "ai_tool":
                continue
            for group in groups or []:
                for c in group or []:
                    if c.get("type") == "ai_tool" and c.get("node") == AGENT_NODE_NAME:
                        names.add(source)
    return names


def agent_system_message(workflow: dict) -> str:
    """Return the agent's system message (expression prefix stripped)."""
    for node in workflow.get("nodes", []):
        if node.get("name") != AGENT_NODE_NAME:
            continue
        sm = ((node.get("parameters") or {}).get("options") or {}).get("systemMessage", "")
        return sm[1:] if sm.startswith("=") else sm
    return ""


def prompt_tool_references(text: str) -> set:
    """Tool names the prompt tells the model to use: call form, bullet list, annotations."""
    refs = set(CALL_RE.findall(text)) | set(ANNOTATION_RE.findall(text))
    section = TOOL_LIST_SECTION_RE.search(text)
    if section:
        refs |= set(BULLET_RE.findall(section.group(1)))
    return refs


def prompt_tool_problems(workflow: dict) -> list:
    """Names the prompt uses that are not tools connected to the agent."""
    refs = prompt_tool_references(agent_system_message(workflow))
    node_names = {n.get("name") for n in workflow.get("nodes", [])}
    connected = connected_tool_names(workflow)
    problems = []
    for name in sorted(refs):
        if name not in node_names:
            problems.append(f"{name}: no existe como nodo del workflow")
        elif name not in connected:
            problems.append(f"{name}: nombrada en el prompt pero NO conectada al agente")
    return problems


# 2026-12-01: the static prompt was clean and the loop kept happening. The Decisor
# builds per-turn notes that order tools by name; a dead name there loops the agent
# exactly like a dead name in the prompt. Every Code node is scanned for the names of
# tools that exist in the workflow but are not wired to the agent, ignoring comments.
EXTRA_TOOL_NAMES = {"repartir_envio"}


def strip_js_comments(code: str) -> str:
    """Remove // and /* */ comments, leaving string and template literals intact."""
    out, i, n, quote = [], 0, len(code), None
    while i < n:
        c = code[i]
        if quote:
            out.append(c)
            if c == "\\" and i + 1 < n:
                out.append(code[i + 1])
                i += 2
                continue
            if c == quote:
                quote = None
            i += 1
            continue
        if c in "'\"`":
            quote = c
            out.append(c)
            i += 1
            continue
        if c == "/" and i + 1 < n and code[i + 1] == "/":
            while i < n and code[i] != "\n":
                i += 1
            continue
        if c == "/" and i + 1 < n and code[i + 1] == "*":
            i += 2
            while i + 1 < n and not (code[i] == "*" and code[i + 1] == "/"):
                i += 1
            i += 2
            continue
        out.append(c)
        i += 1
    return "".join(out)


def code_tool_problems(workflow: dict) -> list:
    """Tool names a Code node emits in code (never comments) that the agent lacks."""
    tool_nodes = {n.get("name") for n in workflow.get("nodes", [])
                  if str(n.get("type", "")).endswith("postgresTool")}
    vocabulary = tool_nodes | EXTRA_TOOL_NAMES
    connected = connected_tool_names(workflow)
    problems = []
    for node in workflow.get("nodes", []):
        if node.get("type") != "n8n-nodes-base.code":
            continue
        code = strip_js_comments(((node.get("parameters") or {}).get("jsCode") or ""))
        for name in sorted(vocabulary):
            if re.search(r"(?<![\w.$-])" + re.escape(name) + r"\b", code) and name not in connected:
                problems.append(f"{node.get('name')}: menciona {name}, que NO esta conectada al agente")
    return problems


def tool_reference_problems(workflow: dict) -> list:
    """Every name the model can be told to use, checked against the agent's tools."""
    return prompt_tool_problems(workflow) + code_tool_problems(workflow)


# --- Command handlers ---


def cmd_respaldo(args) -> int:
    """Download and save a workflow backup."""
    wid = resolve_env(args.env)
    api_key = load_api_key()
    base = get_base_url()
    wf = api_request("GET", f"/api/v1/workflows/{wid}", base, api_key)
    backups_dir = get_backups_dir()
    path = write_backup(wf, args.env, backups_dir)
    print(f"backup: {path}")
    print(f"versionId: {wf['versionId']}")
    return 0


def cmd_verificar_prompt(args) -> int:
    """Fail when the agent prompt names a tool that is not connected to it (read-only)."""
    wid = resolve_env(args.env)
    api_key = load_api_key()
    base = get_base_url()
    wf = api_request("GET", f"/api/v1/workflows/{wid}", base, api_key)

    problems = tool_reference_problems(wf)
    if problems:
        for line in problems:
            print(f"REFUSED: {line}")
        return 1
    refs = prompt_tool_references(agent_system_message(wf))
    print(f"OK: las {len(refs)} herramientas que nombra el prompt estan conectadas al agente"
          " y ningun nodo Code nombra una que falte")
    return 0


def cmd_estado(args) -> int:
    """Print workflow status including version info and Decisor md5."""
    wid = resolve_env(args.env)
    api_key = load_api_key()
    base = get_base_url()
    wf = api_request("GET", f"/api/v1/workflows/{wid}", base, api_key)

    decisor = find_decisor_node(wf)
    dec_md5 = md5_text(decisor["parameters"]["jsCode"])

    decisor_file = get_decisor_file()
    repo_md5 = hashlib.md5(decisor_file.read_bytes()).hexdigest()

    print(f"versionId: {wf['versionId']}")
    print(f"activeVersionId: {wf['activeVersionId']}")
    print(f"active: {str(wf.get('active', False)).lower()}")
    print(f"nodes: {len(wf.get('nodes', []))}")
    print(f"decisor_md5: {dec_md5[:8]}")
    print(f"repo_md5_match: {'yes' if dec_md5 == repo_md5 else 'no'}")
    if wf["versionId"] != wf["activeVersionId"]:
        print("WARNING: versionId != activeVersionId — MISMATCH")
    return 0


def cmd_comparar(_args) -> int:
    """Compare staging and produccion node-by-node (read-only)."""
    api_key = load_api_key()
    base = get_base_url()

    stg = api_request("GET", f"/api/v1/workflows/{WORKFLOWS['staging']}", base, api_key)
    prod = api_request("GET", f"/api/v1/workflows/{WORKFLOWS['produccion']}", base, api_key)

    stg_nodes = {n["name"]: n for n in stg.get("nodes", [])}
    prod_nodes = {n["name"]: n for n in prod.get("nodes", [])}

    lines: list[str] = []

    for name in sorted(set(stg_nodes) - set(prod_nodes)):
        lines.append(f"only staging: {name}")
    for name in sorted(set(prod_nodes) - set(stg_nodes)):
        lines.append(f"only produccion: {name}")

    for name in sorted(set(stg_nodes) & set(prod_nodes)):
        sn, pn = stg_nodes[name], prod_nodes[name]
        if sn.get("parameters") != pn.get("parameters"):
            sf = node_fingerprint(sn)
            pf = node_fingerprint(pn)
            lines.append(f"differs: {name} staging={sf} produccion={pf}")

    if lines:
        for line in sorted(lines):
            print(line)
    else:
        print("no differences")
    return 0


def cmd_publicar_decisor(args) -> int:
    """Publish the repo Decisor code to a workflow after safety checks."""
    wid = resolve_env(args.env)
    check_esperado(args.esperado)
    api_key = load_api_key()
    base = get_base_url()

    wf = api_request("GET", f"/api/v1/workflows/{wid}", base, api_key)
    decisor = find_decisor_node(wf)
    live_md5 = md5_text(decisor["parameters"]["jsCode"])

    if not live_md5.startswith(args.esperado):
        print(f"REFUSED: live Decisor md5 {live_md5[:8]} does not start with '{args.esperado}'")
        return 2

    # Backup BEFORE the PUT
    backups_dir = get_backups_dir()
    write_backup(wf, args.env, backups_dir)

    # Read repo Decisor source
    repo_code = get_decisor_file().read_text(encoding="utf-8")
    repo_md5 = md5_text(repo_code)

    # Replace only the Decisor jsCode
    for node in wf["nodes"]:
        if node["name"] == "Decisor":
            node["parameters"]["jsCode"] = repo_code

    # PUT with only the allowed keys
    body = {
        "name": wf["name"],
        "nodes": wf["nodes"],
        "connections": wf["connections"],
        "settings": wf.get("settings", {}),
    }
    api_request("PUT", f"/api/v1/workflows/{wid}", base, api_key, body=body)

    # Verify
    wf2 = api_request("GET", f"/api/v1/workflows/{wid}", base, api_key)
    decisor2 = find_decisor_node(wf2)
    new_md5 = md5_text(decisor2["parameters"]["jsCode"])

    errors: list[str] = []
    if wf2["versionId"] != wf2["activeVersionId"]:
        errors.append(
            f"activeVersionId mismatch: versionId={wf2['versionId']} "
            f"activeVersionId={wf2['activeVersionId']}"
        )
    if new_md5 != repo_md5:
        errors.append("Decisor md5 does not match repo file after publish")
    if len(wf2.get("nodes", [])) != len(wf.get("nodes", [])):
        errors.append("node count changed after publish")

    if errors:
        for err in errors:
            print(f"error: {err}", file=sys.stderr)
        return 1

    print(f"versionId: {wf2['versionId']}")
    print("OK")
    return 0


def cmd_publicar_bloque(args) -> int:
    """Replace one marked block inside a Code node, guarded by a fresh md5 and a backup.

    Only the text between ``// <marker>`` and ``// </marker>`` changes. The command
    refuses when a marker is missing or duplicated, when ``--esperado`` does not
    match the live node md5, or when ``--respaldo`` is not an existing backup file.
    It never runs the workflow.
    """
    wid = resolve_env(args.env)
    check_esperado(args.esperado)

    # A backup must already exist: the operator runs `respaldo <env>` first.
    respaldo = Path(args.respaldo)
    if not respaldo.is_file():
        print(f"REFUSED: --respaldo must point to an existing backup file: {respaldo}")
        return 2

    archivo = Path(args.archivo)
    if not archivo.is_file():
        print(f"error: block file not found: {archivo}", file=sys.stderr)
        return 1
    body = archivo.read_text(encoding="utf-8")

    api_key = load_api_key()
    base = get_base_url()
    wf = api_request("GET", f"/api/v1/workflows/{wid}", base, api_key)

    node = find_node(wf, args.nodo)
    params = node.get("parameters") or {}
    code = params.get("jsCode")
    if code is None:
        print(f"REFUSED: node '{args.nodo}' has no jsCode", file=sys.stderr)
        return 2

    live_md5 = md5_text(code)
    if not live_md5.startswith(args.esperado):
        print(
            f"REFUSED: live md5 of '{args.nodo}' ({live_md5[:8]}) does not start "
            f"with '{args.esperado}'"
        )
        return 2

    try:
        new_code = replace_marker_block(code, args.marcador, body)
    except MarkerError as exc:
        print(f"REFUSED: {exc}")
        return 2

    if new_code == code:
        print("UNCHANGED: the marked block already matches the file")
        return 0

    params["jsCode"] = new_code
    payload = {
        "name": wf["name"],
        "nodes": wf["nodes"],
        "connections": wf["connections"],
        "settings": wf.get("settings", {}),
    }
    api_request("PUT", f"/api/v1/workflows/{wid}", base, api_key, body=payload)

    wf2 = api_request("GET", f"/api/v1/workflows/{wid}", base, api_key)
    node2 = find_node(wf2, args.nodo)
    errors: list[str] = []
    if md5_text(node2["parameters"]["jsCode"]) != md5_text(new_code):
        errors.append("block content does not match the file after publish")
    if wf2["versionId"] != wf2["activeVersionId"]:
        errors.append(
            f"activeVersionId mismatch: versionId={wf2['versionId']} "
            f"activeVersionId={wf2['activeVersionId']}"
        )
    if errors:
        for err in errors:
            print(f"error: {err}", file=sys.stderr)
        return 1

    print(f"versionId: {wf2['versionId']}")
    print("OK")
    return 0


def cmd_restaurar(args) -> int:
    """Restore a workflow from a backup file after safety checks."""
    wid = resolve_env(args.env)
    check_esperado(args.esperado)

    # Validate backup file existence and JSON validity
    backup_path = Path(args.backup)
    if not backup_path.exists():
        print(f"error: backup file not found: {backup_path}", file=sys.stderr)
        return 1
    try:
        backup_wf = json.loads(backup_path.read_text(encoding="utf-8"))
    except (json.JSONDecodeError, UnicodeDecodeError) as exc:
        print(f"error: invalid backup file: {exc}", file=sys.stderr)
        return 1

    missing = [k for k in ("name", "nodes", "connections") if k not in backup_wf]
    if missing:
        print(f"error: backup file lacks keys: {', '.join(missing)}", file=sys.stderr)
        return 1

    # Verify backup belongs to the target workflow
    if backup_wf.get("id") != wid:
        print(f"REFUSED: backup id '{backup_wf.get('id')}' does not match env workflow '{wid}'")
        return 2

    api_key = load_api_key()
    base = get_base_url()

    # GET live workflow to check version prefix
    wf = api_request("GET", f"/api/v1/workflows/{wid}", base, api_key)
    if not wf["versionId"].startswith(args.esperado):
        print(f"REFUSED: live versionId '{wf['versionId']}' does not start with '{args.esperado}'")
        return 2

    # Backup the live state before restoring
    backups_dir = get_backups_dir()
    write_backup(wf, args.env, backups_dir)

    # PUT from backup
    body = {
        "name": backup_wf["name"],
        "nodes": backup_wf["nodes"],
        "connections": backup_wf["connections"],
        "settings": backup_wf.get("settings", {}),
    }
    api_request("PUT", f"/api/v1/workflows/{wid}", base, api_key, body=body)

    # Verify
    wf2 = api_request("GET", f"/api/v1/workflows/{wid}", base, api_key)
    errors: list[str] = []
    if wf2["versionId"] != wf2["activeVersionId"]:
        errors.append(
            f"activeVersionId mismatch after restore: "
            f"versionId={wf2['versionId']} activeVersionId={wf2['activeVersionId']}"
        )
    if len(wf2.get("nodes", [])) != len(backup_wf["nodes"]):
        errors.append("node count differs from the backup after restore")
    backup_decisor = [n for n in backup_wf["nodes"] if n.get("name") == "Decisor"]
    if backup_decisor and md5_text(find_decisor_node(wf2)["parameters"]["jsCode"]) != md5_text(
        backup_decisor[0]["parameters"]["jsCode"]
    ):
        errors.append("Decisor code differs from the backup after restore")
    if errors:
        for err in errors:
            print(f"error: {err}", file=sys.stderr)
        return 1

    print("OK")
    return 0


# --- CLI entry point ---


def main(argv=None) -> int:
    """Parse arguments and dispatch to the appropriate command."""
    parser = argparse.ArgumentParser(description="Cerebro n8n workflow manager")
    sub = parser.add_subparsers(dest="command")

    p_respaldo = sub.add_parser("respaldo", help="Backup a workflow")
    p_respaldo.add_argument("env", help="staging or produccion")

    p_estado = sub.add_parser("estado", help="Show workflow status")
    p_estado.add_argument("env", help="staging or produccion")

    p_ver = sub.add_parser("verificar-prompt", help="Fail if the agent prompt names an unconnected tool")
    p_ver.add_argument("env", help="staging or produccion")

    sub.add_parser("comparar", help="Compare staging and produccion")

    p_pub = sub.add_parser("publicar-decisor", help="Publish Decisor code to env")
    p_pub.add_argument("env", help="staging or produccion")
    p_pub.add_argument("--esperado", required=True, help="Expected md5 prefix of live Decisor")

    p_bloque = sub.add_parser("publicar-bloque",
                              help="Replace only a marked block inside a Code node")
    p_bloque.add_argument("env", help="staging or produccion")
    p_bloque.add_argument("--nodo", required=True, help="Exact node name holding the block")
    p_bloque.add_argument("--marcador", default="pedido-borrador:items",
                          help="Marker name between // <...> and // </...>")
    p_bloque.add_argument("--archivo", required=True, help="File with the new block body")
    p_bloque.add_argument("--esperado", required=True,
                          help="Expected md5 prefix of the live node code")
    p_bloque.add_argument("--respaldo", required=True,
                          help="Existing backup path (run `respaldo <env>` first)")

    p_res = sub.add_parser("restaurar", help="Restore workflow from backup")
    p_res.add_argument("env", help="staging or produccion")
    p_res.add_argument("backup", help="Path to backup JSON file")
    p_res.add_argument("--esperado", required=True, help="Expected versionId prefix")

    args = parser.parse_args(argv)

    if args.command is None:
        parser.print_help(sys.stderr)
        return 2

    handlers = {
        "respaldo": cmd_respaldo,
        "estado": cmd_estado,
        "verificar-prompt": cmd_verificar_prompt,
        "comparar": cmd_comparar,
        "publicar-decisor": cmd_publicar_decisor,
        "publicar-bloque": cmd_publicar_bloque,
        "restaurar": cmd_restaurar,
    }
    return handlers[args.command](args)


if __name__ == "__main__":
    sys.exit(main())
