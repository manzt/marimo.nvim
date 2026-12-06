"""Read, preview, and sync the running notebook's sandbox environment.

Neovim sends this module to the kernel through runtime.execute. The kernel
owns the package manager and reads the manifest from its own source path.
"""

import asyncio
import difflib
import json
import re
from collections import Counter


def declarations(document):
    """Read the manifest's dependency array in declaration order."""
    rows = document.get("dependencies", [])
    if not isinstance(rows, list) or not all(isinstance(row, str) for row in rows):
        raise ValueError("dependencies must be an array of requirements")
    return list(rows)


def replace_rows(document, before, after):
    """Edit the dependency array in place, preserving TOML comments and quoting."""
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


def prepare_manifest(request):
    """Build the manifest for preview or write, without changing the source file.

    A new bare requirement in the package view gets a pin action. An ↑ prefix
    requests an upgrade. Validation errors refer to one-based input lines.
    """
    import tomlkit
    from packaging.requirements import InvalidRequirement, Requirement
    from packaging.utils import canonicalize_name

    editing_manifest = "manifest" in request
    document = tomlkit.parse(request["manifest"] if editing_manifest else request["previous"])
    before = declarations(document)
    lines = before if editing_manifest else request["lines"]
    rows, actions, errors = [], {}, []
    package_counts = Counter()
    for number, line in enumerate(lines, 1):
        text = line.strip()
        if not text and not editing_manifest:
            continue
        upgrade = not editing_manifest and text.startswith("↑ ")
        row = text[2:].strip() if upgrade else text
        try:
            requirement = Requirement(row)
        except InvalidRequirement as error:
            errors.append({"line": number, "message": str(error).splitlines()[0]})
            continue
        rows.append(row)
        name = canonicalize_name(requirement.name)
        package_counts[name] += 1
        if upgrade and name == "marimo":
            raise ValueError("marimo is managed by the running sandbox")
        if upgrade:
            actions[row] = "upgrade"
        elif (
            not editing_manifest
            and name != "marimo"
            and row not in before
            and not (requirement.specifier or requirement.marker or requirement.url)
        ):
            actions[row] = "pin"
    if errors:
        return {"error": "Invalid dependency declaration", "issues": errors}
    for row, action in request.get("actions", {}).items():
        if row in rows:
            actions.setdefault(row, action)
    for row in actions:
        name = Requirement(row).name
        if package_counts[canonicalize_name(name)] > 1:
            raise ValueError("Edit the individual version constraints for " + name)
    if request["operation"] == "write" and "marimo" not in package_counts:
        raise ValueError("The manifest must include marimo (for example, marimo or marimo[lsp]) before syncing")
    if not editing_manifest:
        replace_rows(document, before, rows)
    return {"manifest": request["manifest"] if editing_manifest else tomlkit.dumps(document), "actions": actions}


def upgrade_target(row: str) -> str:
    """Release an exact version pin for an upgrade, keeping any requested extras."""
    from packaging.requirements import Requirement

    requirement = Requirement(row)
    specs = list(requirement.specifier)
    if len(specs) == 1 and specs[0].operator == "==" and "*" not in specs[0].version and not requirement.marker:
        extras = "[" + ",".join(sorted(requirement.extras)) + "]" if requirement.extras else ""
        return requirement.name + extras
    return row


def read_snapshot(manager, sandbox, metadata, *, require_tree):
    """Read the manifest and installed dependencies for the panel.

    Opening the panel requires a dependency tree. After a failed install,
    the manifest can still be returned so the user can repair the draft.
    """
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
    return {
        "manifest": text,
        "rows": declarations(tomlkit.parse(text)),
        "backend": sandbox.backend,
        "roots": roots,
        "nodes": nodes,
    }


def installer_message(line):
    """Extract a progress message from one line of package manager output."""
    line = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", line).strip()
    package = re.fullmatch(r"([+-])\s+([\w.-]+)(?:==([^\s]+))?", line)
    if package:
        verb = "Installed" if package[1] == "+" else "Removed"
        return f"{verb} {package[2]}" + (f" {package[3]}" if package[3] else "")
    if re.match(r"^(Resolving|Resolved|Preparing|Prepared|Downloading|Downloaded|Installing|Installed|Uninstalled|Updating)\b", line):
        return re.sub(r"\S+://\S+", "package source", line)[:180]
    return None


async def execute_request(request, progress):
    """Read the sandbox, preview edits, or save the manifest and sync packages."""
    try:
        from marimo._code_mode import get_context
        from marimo._environments import script_metadata as metadata
        from marimo._runtime.packages.sandbox_package_manager import (
            SandboxPackageManager,
        )
        from packaging.requirements import Requirement

        manager = get_context()._kernel.packages_callbacks.package_manager
        if not isinstance(manager, SandboxPackageManager) or manager.backend not in ("uv", "pixi"):
            return {"error": "MarimoEnv supports running uv and Pixi notebook sandboxes"}
        sandbox = manager._sandbox
        # Check the private package APIs before a write can change the manifest.
        add_requirement, sync_environment = sandbox.add, sandbox.sync_async
        write_manifest, notebook_file_lock = metadata.write_manifest, metadata.notebook_file_lock
        for operation in (
            add_requirement, sync_environment, write_manifest, notebook_file_lock,
            metadata.read_manifest, manager.dependency_tree,
        ):
            if not callable(operation):
                return {"error": "Unsupported marimo package management API: missing sandbox operation"}
        source = sandbox.source
    except (ImportError, AttributeError) as error:
        return {"error": "Unsupported marimo package management API: " + str(error)}

    if request["operation"] == "read":
        return {"snapshot": await asyncio.to_thread(read_snapshot, manager, sandbox, metadata, require_tree=True)}

    prepared = prepare_manifest(request)
    if "error" in prepared or request["operation"] == "preview":
        return prepared

    # Record the whole validated draft before synchronizing. A resolver failure
    # can leave a saved manifest, which the editor must be able to fix or retry.
    current_manifest = request["previous"]
    draft_manifest = prepared["manifest"]
    if draft_manifest != current_manifest:
        current_manifest = write_manifest(source, draft_manifest, previous=current_manifest)
        if current_manifest.rstrip() != draft_manifest.rstrip():
            return {"error": "Manifest changed during sync. Use R to reload."}
    elif metadata.read_manifest(source) != current_manifest:
        return {"error": "Manifest changed on the host. Use R to reload before writing."}
    remaining_actions = prepared["actions"].copy()
    loop = asyncio.get_running_loop()

    def report_line(line):
        message = installer_message(line)
        if message:
            loop.call_soon_threadsafe(progress, message)

    def resolve_requirement(row, action, expected_manifest):
        with notebook_file_lock(source):
            if metadata.read_manifest(source) != expected_manifest:
                raise metadata.ManifestConflictError("Manifest changed during sync. Use R to reload.")
            target = upgrade_target(row) if action == "upgrade" else row
            add_requirement(target, upgrade=action == "upgrade", on_output=report_line)
            return metadata.read_manifest(source)

    reply = {}
    try:
        for row, action in prepared["actions"].items():
            verb = "Upgrading" if action == "upgrade" else "Installing"
            progress(f"{verb} {Requirement(row).name}")
            current_manifest = await asyncio.to_thread(resolve_requirement, row, action, current_manifest)
            del remaining_actions[row]
        if not prepared["actions"]:
            await sync_environment(on_output=report_line)
    except metadata.ManifestConflictError as error:
        return {"error": str(error)}
    except Exception as error:  # noqa: BLE001 - Any installer failure can leave a saved draft.
        reply["error"] = f"Manifest saved. Package sync failed: {error}"
    # A successful sync must return the manifest this request actually saved.
    snapshot = await asyncio.to_thread(read_snapshot, manager, sandbox, metadata, require_tree=False)
    if not reply and snapshot["manifest"] != current_manifest:
        return {"error": "Manifest changed during sync. Use R to reload."}
    return {**reply, "actions": remaining_actions, "snapshot": snapshot}


async def respond(payload: str):
    """Handle one JSON request. Return its reply and print numbered progress messages."""
    step = 0
    previous_message = None

    def progress(message):
        nonlocal previous_message, step
        if message != previous_message:
            previous_message = message
            step += 1
            print("marimo.nvim/env-progress " + json.dumps([step, message]), flush=True)

    try:
        return await execute_request(json.loads(payload), progress)
    except Exception as error:  # noqa: BLE001 - The Lua caller expects errors as JSON.
        return {"error": str(error) or type(error).__name__}
