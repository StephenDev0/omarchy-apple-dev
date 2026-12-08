"""Read Xcode's JSON project format into the adapter generator's object graph."""

import json
import re
from pathlib import Path


def read_xcproj(path):
    # Xcode permits comments and trailing commas. Match strings first to
    # preserve URLs, escaped quotes, and comment-like text in build settings.
    string = r'"(?:[^"\\]|\\.)*"'
    source = Path(path).read_text(encoding="utf-8")
    source = re.sub(string + r"|//[^\n]*|/\*[\s\S]*?\*/",
                    lambda m: m[0] if m[0].startswith('"') else " ", source)
    source = re.sub(string + r"|,(?=\s*[}\]])",
                    lambda m: m[0] if m[0].startswith('"') else "", source)
    data = json.loads(source)
    objects = {}
    warnings = []

    def add(isa, **fields):
        key = str(len(objects))
        objects[key] = dict(isa=isa, **fields)
        return key

    def configurations(settings):
        names = data["configurations"]
        entries = []
        for name in names:
            selected = {k: v for k, v in settings.items() if "[config=" not in k}
            condition = f"[config={name}]"
            selected.update({
                k.replace(condition, ""): v for k, v in settings.items()
                if condition in k
            })
            entries.append(add("XCBuildConfiguration", name=name, buildSettings=selected))
        return add("XCConfigurationList", buildConfigurations=entries)

    requirements = {
        "up-to-next-major-version": ("upToNextMajorVersion", "minimumVersion"),
        "up-to-next-minor-version": ("upToNextMinorVersion", "minimumVersion"),
        "exact-version": ("exactVersion", "version"),
        "branch": ("branch", "branch"),
        "revision": ("revision", "revision"),
    }
    packages = {}
    for package in data.get("packages", []):
        if package["kind"] == "local":
            location = package["path"]
            ref = add("XCLocalSwiftPackageReference", relativePath=location)
        else:
            location = package["repository"]
            requirement, version = next(iter(package["version"].items()))
            if requirement not in requirements:
                warnings.append(f"unsupported package requirement {requirement!r} for {location}")
                continue
            kind, field = requirements[requirement]
            ref = add("XCRemoteSwiftPackageReference", repositoryURL=location,
                      requirement={"kind": kind, field: version})
        label = Path(location.rstrip("/")).name.removesuffix(".git").lower()
        packages[label] = ref

    for target in data["targets"]:
        name = target["name"]
        kind = target["product-type"]
        if kind != "application":
            warnings.append(f"project.xcproj target {name!r} ({kind}) is not converted")
            continue
        phases = {
            "compile-sources": add("PBXSourcesBuildPhase", files=[]),
            "resources": add("PBXResourcesBuildPhase", files=[]),
            "frameworks": add("PBXFrameworksBuildPhase", files=[]),
        }
        for phase in target.get("build-phases", []):
            if isinstance(phase, dict) and phase.get("kind") != "copy":
                warnings.append(f"project.xcproj build phase {phase.get('name', phase['kind'])!r} is not converted")
        groups = []
        explicit = []
        products = []
        for member in target.get("package-product-members", []):
            ref = packages.get(member["package"].lower())
            if ref is None:
                warnings.append(f"package {member['package']!r} for target {name!r} is not converted")
                continue
            products.append(add("XCSwiftPackageProductDependency", package=ref,
                                productName=member["product-name"]))
        target_id = add("PBXNativeTarget", name=name, productType="com.apple.product-type.application",
                        buildConfigurationList=configurations(target.get("build-settings", {})),
                        buildPhases=list(phases.values()), fileSystemSynchronizedGroups=groups,
                        packageProductDependencies=products)

        def add_files(files, parent=Path()):
            for entry in files:
                path = parent / entry.get("path", "")
                if entry.get("kind") == "group":
                    add_files(entry.get("children", []), path)
                    continue
                members = entry.get("target-membership", [])
                if name in members and entry.get("kind") == "folder":
                    exceptions = [
                        add("PBXFileSystemSynchronizedBuildFileExceptionSet", target=target_id,
                            membershipExceptions=exception.get("exclusions", []))
                        for exception in entry.get("membership-exceptions", [])
                        if exception.get("target") == name
                    ]
                    groups.append(add("PBXFileSystemSynchronizedRootGroup", path=str(path),
                                      exceptions=exceptions))
                    continue
                for membership in members:
                    member, _, phase = membership.partition("/")
                    if member != name:
                        continue
                    phase = phase or ("compile-sources" if path.suffix == ".swift" else "resources")
                    if phase not in phases:
                        warnings.append(f"project.xcproj membership {membership!r} is not converted")
                        continue
                    explicit.append((path, phase))

        add_files(data.get("files", []))
        for path, phase in explicit:
            covered = any(path.is_relative_to(objects[group]["path"]) and
                          not any(str(path.relative_to(objects[group]["path"])) in
                                  objects[exception]["membershipExceptions"]
                                  for exception in objects[group]["exceptions"])
                          for group in groups)
            if not covered:
                ref = add("PBXFileReference", path=str(path))
                objects[phases[phase]]["files"].append(add("PBXBuildFile", fileRef=ref))

    root = add("PBXProject", developmentRegion=data.get("localizations", {}).get("development"),
               buildConfigurationList=configurations(data.get("build-settings", {})))
    return {"objects": objects, "rootObject": root}, warnings
