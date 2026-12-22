#!/usr/bin/env python3
"""Offline structural check of scene v2 examples; never builds or launches the App.

The App's skin.check method is the authority for expression and component compilation.
"""
import argparse
import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCHEMA = ROOT / "docs/skin-package-v2.schema.json"


def check(directory):
    directory = directory.resolve()
    manifest = json.loads((directory / "manifest.json").read_text())
    schema = json.loads(SCHEMA.read_text())
    allowed = set(schema["$defs"]["node"]["properties"])
    structural_keys = {"type", "id", "children", "template", "cases", "default", "component", "variants", "on", "mask", "style"}
    style_allowed = (allowed - structural_keys) | {"variants", "extends"}
    node_types = set(schema["$defs"]["node"]["properties"]["type"]["enum"])
    components = set(schema["$defs"]["node"]["properties"]["component"]["enum"])
    if manifest.get("formatVersion") != 2 or manifest.get("hostAPIVersion") != 2:
        raise ValueError("manifest requires formatVersion 2 and hostAPIVersion 2")
    descriptor = manifest.get("descriptor", {})
    if not descriptor.get("id") or not descriptor.get("name"):
        raise ValueError("descriptor requires id and name")
    author = manifest.get("author")
    if author is not None and (not isinstance(author, str) or not author.strip() or len(author) > 24):
        raise ValueError("author must be 1 to 24 characters")
    sidebar = manifest.get("sidebar")
    if sidebar is not None:
        if not isinstance(sidebar, dict) or set(sidebar) - {"visible", "label", "showsAuthor", "showsAuthorPrefix"}:
            raise ValueError("sidebar takes only visible, label, showsAuthor and showsAuthorPrefix")
        label = sidebar.get("label")
        if label is not None and (not isinstance(label, str) or len(label) > 12):
            raise ValueError("sidebar.label must be at most 12 characters")
        if sidebar.get("showsAuthor") and not (author or "").strip():
            raise ValueError("sidebar.showsAuthor requires author")

    def resource(path):
        if not isinstance(path, str) or path.startswith(("/", "=")) or ".." in pathlib.PurePosixPath(path).parts or ":" in path:
            raise ValueError(f"invalid resource path: {path}")
        resolved = (directory / path).resolve()
        if not resolved.is_relative_to(directory) or not resolved.is_file():
            raise ValueError(f"missing or escaped resource: {path}")
        return resolved

    preview = manifest.get("preview")
    if preview is not None:
        if isinstance(preview, str):
            paths = [preview]
        elif isinstance(preview, dict) and set(preview) <= {"image", "dark", "themed"} and "image" in preview:
            if not isinstance(preview.get("themed", False), bool):
                raise ValueError("preview.themed is a boolean")
            paths = [preview["image"]] + ([preview["dark"]] if "dark" in preview else [])
        else:
            raise ValueError("preview is a path or {image, dark, themed}")
        for path in paths:
            if not isinstance(path, str) or pathlib.PurePosixPath(path).suffix.lower() not in {".png", ".jpg", ".jpeg", ".heic"}:
                raise ValueError("preview must name a png, jpg or heic image")
            resource(path)

    scenes = list(manifest.get("scenes", {}).values())
    if isinstance(manifest.get("scene"), str):
        scenes.append(json.loads(resource(manifest["scene"]).read_text()))
    elif manifest.get("scene"):
        scenes.append(manifest["scene"])
    if not scenes:
        raise ValueError("a v2 package requires a scene")
    for font in manifest.get("fonts", []):
        resource(font)
    count = 0

    manifest_styles = manifest.get("styles")
    if manifest_styles is None:
        manifest_styles = {}
    elif not isinstance(manifest_styles, dict):
        raise ValueError("manifest.styles must be an object")

    def parse_style_names(raw, path, label):
        if isinstance(raw, str):
            if not raw:
                raise ValueError(f"{path}: {label} must be a non-empty style name")
            return [raw]
        if isinstance(raw, list):
            for index, item in enumerate(raw):
                if not isinstance(item, str) or not item:
                    raise ValueError(f"{path}[{index}]: {label} must be a non-empty style name")
            return raw
        raise ValueError(f"{path}: {label} must be a style name or list of style names")

    def validate_styles(styles, scene_style_keys):
        visiting = []
        visiting_set = set()
        visited = set()

        def style_path(name):
            return f"$.scene.styles.{name}" if name in scene_style_keys else f"$.styles.{name}"

        def visit_style(name):
            if name in visited:
                return
            if name in visiting_set:
                cycle = " -> ".join(visiting[visiting.index(name):] + [name])
                raise ValueError(f"{style_path(name)}.extends: cyclic style inheritance: {cycle}")
            entry = styles[name]
            if not isinstance(entry, dict):
                raise ValueError(f"{style_path(name)}: style definition must be an object")
            unknown_keys = set(entry) - style_allowed
            if unknown_keys:
                raise ValueError(f"{style_path(name)}: unknown style keys {sorted(unknown_keys)}")
            if "variants" in entry and not isinstance(entry["variants"], list):
                raise ValueError(f"{style_path(name)}.variants: variants must be an array")
            visiting.append(name)
            visiting_set.add(name)
            if "extends" in entry:
                for parent in parse_style_names(entry["extends"], f"{style_path(name)}.extends", "extends"):
                    if parent not in styles:
                        raise ValueError(f"{style_path(name)}.extends: unknown style {parent}")
                    visit_style(parent)
            visiting.pop()
            visiting_set.remove(name)
            visited.add(name)

        for style_name in sorted(styles):
            visit_style(style_name)

    def node(value, path, templates, styles, chain=(), depth=0, repeated=False):
        nonlocal count
        count += 1
        if count > 2000 or depth >= 64:
            raise ValueError(f"{path}: scene limit exceeded")
        if not isinstance(value, dict) or value.get("type") not in node_types:
            raise ValueError(f"{path}: unknown or missing node type")
        unknown = set(value) - allowed
        if unknown:
            raise ValueError(f"{path}: unknown keys {sorted(unknown)}")
        if "style" in value:
            for style_name in parse_style_names(value["style"], path + ".style", "style"):
                if style_name not in styles:
                    raise ValueError(f"{path}.style: unknown style {style_name}")
        kind = value["type"]
        if kind == "use":
            name = value.get("name")
            if name in chain or name not in templates:
                raise ValueError(f"{path}: missing or cyclic template {name}")
            return node(templates[name], path + ".use", templates, styles, chain + (name,), depth + 1, repeated)
        if kind in ("image", "video", "shader"):
            resource(value.get("path"))
        if kind == "component" and value.get("component") not in components:
            raise ValueError(f"{path}: unknown component {value.get('component')}")
        native = kind == "lyrics" or value.get("component") in ("lyrics.native", "lyrics.panel")
        if native and repeated:
            raise ValueError(f"{path}: native lyrics cannot repeat")
        children = value.get("children", [])
        if kind == "repeat":
            if "template" not in value:
                raise ValueError(f"{path}: repeat requires template")
            children = [value["template"]]
        if kind == "switch":
            children = value.get("cases", []) + ([value["default"]] if "default" in value else [])
        ids = [c["id"] for c in children if "id" in c]
        if len(set(ids)) != len(ids):
            raise ValueError(f"{path}: duplicate sibling ids")
        totals = [node(child, f"{path}.children[{i}]", templates, styles, chain, depth + 1, repeated or kind == "repeat") for i, child in enumerate(children)]
        if "mask" in value:
            totals.append(node(value["mask"], path + ".mask", templates, styles, chain, depth + 1, repeated))
        return int(native) + (max(totals, default=0) if kind == "switch" else sum(totals))

    for scene in scenes:
        scene_styles = scene.get("styles")
        if scene_styles is None:
            scene_styles = {}
        elif not isinstance(scene_styles, dict):
            raise ValueError("scene.styles must be an object")
        merged_styles = {**manifest_styles, **scene_styles}
        validate_styles(merged_styles, set(scene_styles))
        templates = dict(scene.get("components", {}))
        for path in (directory / "components").glob("*.json"):
            templates[path.stem] = json.loads(path.read_text())
        if node(scene["root"], "$.scene.root", templates, merged_styles) > 1:
            raise ValueError("a scene supports one native lyrics instance")
    for path in directory.rglob("*"):
        if path.is_symlink():
            raise ValueError(f"symlink forbidden: {path.name}")
    return descriptor["id"], count


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directories", nargs="*", type=pathlib.Path)
    parser.add_argument("--all-examples", action="store_true")
    args = parser.parse_args()
    directories = args.directories
    if args.all_examples:
        directories += sorted(p.parent for p in (ROOT / "docs/examples/skins").glob("*/manifest.json"))
    if not directories:
        parser.error("provide a directory or --all-examples")
    failed = False
    for directory in directories:
        try:
            identifier, count = check(directory)
            print(f"OK {identifier}: {count} nodes (structural check)")
        except (ValueError, KeyError, OSError, TypeError) as error:
            failed = True
            print(f"FAIL {directory}: {error}", file=sys.stderr)
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
