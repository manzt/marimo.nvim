"""Runs in the notebook's scratch runtime, shipped as source by :MarimoEnv."""

import asyncio
import difflib
import json
import re
from collections import Counter


def declarations(document):
    rows = document.get("dependencies", [])
    if not isinstance(rows, list) or not all(isinstance(row, str) for row in rows):
        raise ValueError("dependencies must be an array of requirements")
    return list(rows)


def replace_rows(document, before, after):
    import tomlkit

    if before == after:
        return
    if "dependencies" not in document:
        document["dependencies"] = tomlkit.array().multiline(True)
    items = document["dependencies"]
    # Work backwards. Unedited entries keep their quoting and comments.
    for tag, a, b, c, d in reversed(difflib.SequenceMatcher(None, before, after, autojunk=False).get_opcodes()):
        if tag == "equal":
            continue
        overlap = min(b - a, d - c)
        for i in range(overlap):
            items[a + i] = after[c + i]
        for i in reversed(range(a + overlap, b)):
            del items[i]
        for i in range(overlap, d - c):
            items.insert(a + i, after[c + i])


def plan(request):
    import tomlkit
    from packaging.requirements import InvalidRequirement, Requirement
    from packaging.utils import canonicalize_name

    document = tomlkit.parse(request["previous"])
    before = declarations(document)
    raw = "manifest" in request
    if raw:
        document = tomlkit.parse(request["manifest"])
    lines = declarations(document) if raw else request["lines"]
    rows, actions, errors = [], {}, []
    for number, line in enumerate(lines, 1):
        text = line.strip()
        if not text and not raw:
            continue
        upgrade = not raw and text.startswith("↑ ")
        row = text[2:].strip() if upgrade else text
        try:
            req = Requirement(row)
        except InvalidRequirement as error:
            errors.append({"line": number, "message": str(error).splitlines()[0]})
            continue
        rows.append(row)
        managed = canonicalize_name(req.name) == "marimo"
        if upgrade and managed:
            raise ValueError("marimo is managed by the running sandbox")
        if upgrade:
            actions[row] = "upgrade"
        elif not raw and not managed and row not in before and not (req.specifier or req.marker or req.url):
            actions[row] = "pin"
    if errors:
        return {"error": "Invalid dependency declaration", "issues": errors}
    for row, action in request.get("actions", {}).items():
        if row in rows:
            actions.setdefault(row, action)
    counts = Counter(canonicalize_name(Requirement(row).name) for row in rows)
    for row in actions:
        if counts[canonicalize_name(Requirement(row).name)] > 1:
            raise ValueError("Edit the individual version constraints for " + Requirement(row).name)
    if request["operation"] == "write" and "marimo" not in counts:
        raise ValueError("The manifest must include marimo (for example, marimo or marimo[lsp]) before syncing")
    if not raw:
        replace_rows(document, before, rows)
    return {"manifest": request["manifest"] if raw else tomlkit.dumps(document), "actions": actions}


def upgrade_target(row):
    from packaging.requirements import Requirement

    req = Requirement(row)
    specs = list(req.specifier)
    if len(specs) == 1 and specs[0].operator == "==" and "*" not in specs[0].version and not req.marker:
        extras = "[" + ",".join(sorted(req.extras)) + "]" if req.extras else ""
        return req.name + extras
    return row


def snapshot(manager, sandbox, metadata, require_tree):
    import tomlkit

    tree = manager.dependency_tree()
    if tree is None and require_tree:
        raise ValueError("MarimoEnv requires an available uv or Pixi sandbox dependency tree")
    nodes = {}
    def visit(node):
        key = node.name + ("==" + node.version if node.version else "")
        if key not in nodes or (node.dependencies and not nodes[key]):
            nodes[key] = []
            nodes[key] = [visit(child) for child in node.dependencies]
        return key
    roots = [visit(node) for node in tree.dependencies] if tree is not None else []
    text = metadata.read_manifest(sandbox.source)
    return {"manifest": text, "rows": declarations(tomlkit.parse(text)), "backend": sandbox.backend,
            "roots": roots, "nodes": nodes}


def installer_message(line):
    line = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", line).strip()
    package = re.fullmatch(r"([+-])\s+([\w.-]+)(?:==([^\s]+))?", line)
    if package:
        verb = "Installed" if package[1] == "+" else "Removed"
        return f"{verb} {package[2]}" + (f" {package[3]}" if package[3] else "")
    if re.match(r"^(Resolving|Resolved|Preparing|Prepared|Downloading|Downloaded|Installing|Installed|Uninstalled|Updating)\b", line):
        return re.sub(r"\S+://\S+", "package source", line)[:180]
    return None


async def environment(request, progress):
    try:
        from packaging.requirements import Requirement
        from marimo._code_mode import get_context
        from marimo._environments import script_metadata as metadata
        from marimo._runtime.packages.sandbox_package_manager import SandboxPackageManager

        manager = get_context()._kernel.packages_callbacks.package_manager
        if not isinstance(manager, SandboxPackageManager) or manager.backend not in ("uv", "pixi"):
            return {"error": "MarimoEnv supports running uv and Pixi notebook sandboxes"}
        sandbox = manager._sandbox
        # Check the private interfaces before allowing a write.
        for fn in (metadata.read_manifest, metadata.write_manifest, metadata.notebook_file_lock,
                   sandbox.add, sandbox.sync_async, manager.dependency_tree):
            if not callable(fn):
                raise AttributeError("missing sandbox operation")
        source = sandbox.source
    except (ImportError, AttributeError) as error:
        return {"error": "Unsupported marimo package management API: " + str(error)}

    if request["operation"] == "read":
        return {"snapshot": await asyncio.to_thread(snapshot, manager, sandbox, metadata, True)}

    prepared = plan(request)
    if "error" in prepared or request["operation"] == "preview":
        return prepared

    # Record the whole validated draft before synchronizing. A resolver failure
    # can leave a saved manifest, which the editor must be able to fix or retry.
    previous = request["previous"]
    current = metadata.read_manifest(source)
    if previous != current:
        return {"error": "Manifest changed on the host. Use R to reload before writing."}
    text = prepared["manifest"]
    if text != current:
        current = metadata.write_manifest(source, text, previous=current)
        if current.rstrip() != text.rstrip():
            return {"error": "Manifest changed during sync. Use R to reload."}
    remaining = prepared["actions"].copy()
    loop = asyncio.get_running_loop()

    def report_line(line):
        message = installer_message(line)
        if message:
            loop.call_soon_threadsafe(progress, message)

    def resolve_one(row, action, expected):
        with metadata.notebook_file_lock(source):
            if metadata.read_manifest(source) != expected:
                raise metadata.ManifestConflictError("Manifest changed during sync. Use R to reload.")
            target = upgrade_target(row) if action == "upgrade" else row
            sandbox.add(target, upgrade=action == "upgrade", on_output=report_line)
            return metadata.read_manifest(source)

    result = {}
    try:
        for row, action in prepared["actions"].items():
            verb = "Upgrading" if action == "upgrade" else "Installing"
            progress(f"{verb} {Requirement(row).name}")
            current = await asyncio.to_thread(resolve_one, row, action, current)
            del remaining[row]
        if not prepared["actions"]:
            await sandbox.sync_async(on_output=report_line)
    except metadata.ManifestConflictError as error:
        return {"error": str(error)}
    except Exception as error:
        result["error"] = "Manifest saved; sync incomplete: " + str(error)
    # Never silently rebase a local draft onto another client's write.
    if metadata.read_manifest(source) != current and not result:
        return {"error": "Manifest changed during sync. Use R to reload."}
    result["actions"] = remaining
    result["snapshot"] = await asyncio.to_thread(snapshot, manager, sandbox, metadata, False)
    return result


async def respond(payload):
    step = 0
    previous = None

    def progress(message):
        nonlocal previous, step
        if message != previous:
            previous = message
            step += 1
            print("marimo.nvim/env-progress " + json.dumps([step, message]), flush=True)

    try:
        return await environment(json.loads(payload), progress)
    except Exception as error:
        return {"error": str(error) or type(error).__name__}
