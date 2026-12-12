#!/usr/bin/env python3
"""Collect native runtime dependencies, notices and matching package sources in CI."""
import argparse
import hashlib
import json
import os
import pathlib
import platform
import re
import shutil
import subprocess
import tempfile
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET
import zipfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
SWIFT_TAG = "swift-6.1.2-RELEASE"
# Microsoft publishes the current attachment at https://visualstudio.microsoft.com/license-terms/vs2022-cruntime/
VC_RUNTIME_LICENSE_URL = "https://visualstudio.microsoft.com/wp-content/uploads/2026/07/Visual-C-Runtime-2015-2022-License-1-2-1.docx"
VC_RUNTIME_LICENSE_SHA256 = "f1e3d56ceb2ad68aae0711b910375009e651ac5530fa0760f0dea6e81e54fae1"
LINUX_LAUNCHER = '''#!/bin/sh
set -eu
root=$(dirname "$(readlink -f "$0")")
export PATH="$root/runtime/bin:$PATH"
export LD_LIBRARY_PATH="$root/runtime/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export FONTCONFIG_FILE="$root/runtime/fonts.conf"
exec "$root/runtime/bin/overlay" "$@"
'''
FONT_CONFIG = '''<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<fontconfig><dir prefix="relative">fonts</dir><cachedir prefix="xdg">fontconfig</cachedir></fontconfig>
'''


def run(*args):
    try:
        return subprocess.check_output(args, text=True, stderr=subprocess.PIPE).strip()
    except subprocess.CalledProcessError as error:
        if error.stderr and hasattr(error, "add_note"):
            error.add_note(error.stderr)
        raise


def digest(path):
    checksum = hashlib.sha256()
    with pathlib.Path(path).open("rb") as stream:
        while block := stream.read(256 * 1024):
            checksum.update(block)
    return checksum.hexdigest()


def download(url, path):
    print("Fetching " + path.name, flush=True)
    with urllib.request.urlopen(url, timeout=120) as response, path.open("wb") as output:
        shutil.copyfileobj(response, output)


def download_vc_runtime_license(path):
    with tempfile.TemporaryDirectory(dir=path.parent) as directory:
        candidate = pathlib.Path(directory) / path.name
        try:
            download(VC_RUNTIME_LICENSE_URL, candidate)
        except urllib.error.HTTPError as error:
            if error.code != 403:
                raise
            # Microsoft's public attachment intermittently rejects urllib in CI.
            # Use the installed curl client against the same HTTPS URL.
            print("Retrying Microsoft runtime license with curl", flush=True)
            subprocess.run(["curl", "--fail", "--location", "--silent", "--show-error",
                            "--proto", "=https", "--max-time", "120", "--retry", "2",
                            "--output", str(candidate), VC_RUNTIME_LICENSE_URL], check=True)
        if digest(candidate) != VC_RUNTIME_LICENSE_SHA256:
            raise ValueError("Microsoft VC runtime license checksum mismatch")
        candidate.replace(path)


def copy_git_source_notices(archive, destination, tar_tool, names, notice):
    info = next((p for p in names if p.endswith("/.SRCINFO")), None)
    if not info:
        return 0
    source_info = run(str(tar_tool), "-xOf", pathlib.Path(archive).as_posix(), "--", info)
    count = 0
    git_env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    for source in re.findall(r"^\s*source(?:_\w+)? = (\S*git\+\S+)$", source_info, re.M):
        alias, separator, url = source.partition("::")
        if not separator:
            url, alias = source, source.split("#", 1)[0].rsplit("/", 1)[-1].removesuffix(".git")
        prefix = info.rsplit("/", 1)[0] + "/" + alias + "/"
        refs = {}
        if prefix + "packed-refs" in names:
            packed = run(str(tar_tool), "-xOf", pathlib.Path(archive).as_posix(), "--", prefix + "packed-refs")
            refs.update((ref, sha) for sha, ref in re.findall(r"^([0-9a-f]{40}) (refs/\S+)$", packed, re.M))
        kind, _, revision = url.partition("#")[2].partition("=")
        if kind != "commit":
            reference = {"tag": "refs/tags/", "branch": "refs/heads/"}.get(kind, "") + revision
            if not reference:
                head = run(str(tar_tool), "-xOf", pathlib.Path(archive).as_posix(), "--", prefix + "HEAD")
                reference = head.removeprefix("ref: ")
            if prefix + reference in names:
                revision = run(str(tar_tool), "-xOf", pathlib.Path(archive).as_posix(), "--", prefix + reference)
            else:
                revision = refs.get(reference, reference)
        if not re.fullmatch(r"[0-9a-f]{7,40}", revision):
            raise ValueError("Unresolved source revision: " + source)
        with tempfile.TemporaryDirectory() as temporary:
            repository = pathlib.Path(temporary)
            subprocess.run(["git", "init", "--bare", "--template=", str(repository)], env=git_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True)
            # Read only Git objects; never restore the archive's config, hooks, worktree or alternates.
            for member in names:
                relative = member.removeprefix(prefix)
                if not member.startswith(prefix) or not re.fullmatch(r"objects/(?:[0-9a-f]{2}/[0-9a-f]{38}|pack/pack-[0-9a-f]{40}\.(?:pack|idx))", relative):
                    continue
                output = repository / relative
                output.parent.mkdir(parents=True, exist_ok=True)
                with output.open("wb") as stream:
                    subprocess.run([str(tar_tool), "-xOf", pathlib.Path(archive).as_posix(), "--", member], stdout=stream, check=True)
            command = ["git", "--git-dir=" + str(repository)]
            paths = subprocess.check_output([*command, "ls-tree", "-r", "--name-only", revision], env=git_env, text=True).splitlines()
            for index, path in enumerate(paths):
                name = pathlib.PurePosixPath(path).name
                if notice.fullmatch(name):
                    output = pathlib.Path(destination) / (f"git-{count}-{index}-" + re.sub(r"[^A-Za-z0-9._-]", "_", name))
                    output.parent.mkdir(parents=True, exist_ok=True)
                    output.write_bytes(subprocess.check_output([*command, "show", revision + ":" + path], env=git_env))
                    count += 1
    return count


def copy_source_notices(archive, destination, tar_tool, nested=True):
    """Read notice contents without extracting archive paths or executing build recipes."""
    names = run(str(tar_tool), "-tf", pathlib.Path(archive).as_posix()).splitlines()
    notice = re.compile(r"^(?:copying|copyright|licen[cs]e|notice|authors|patents)(?:[._-].*)?$", re.I)
    count = 0
    with tempfile.TemporaryDirectory() as temporary:
        for index, member in enumerate(names):
            if member.endswith("/"):
                continue
            name = pathlib.PurePosixPath(member).name
            is_notice = notice.fullmatch(name)
            is_archive = nested and re.search(r"(?:\.tar(?:\.(?:gz|bz2|xz|zst))?|\.tgz|\.zip)$", name, re.I)
            if not (is_notice or is_archive):
                continue
            path = pathlib.PurePosixPath(member)
            if path.is_absolute() or ".." in path.parts or "\\" in member or ":" in member:
                raise ValueError("Unsafe source archive member: " + member)
            safe_name = re.sub(r"[^A-Za-z0-9._-]", "_", name)
            output = pathlib.Path(destination if is_notice else temporary) / f"{index}-{safe_name}"
            output.parent.mkdir(parents=True, exist_ok=True)
            with output.open("wb") as stream:
                subprocess.run([str(tar_tool), "-xOf", pathlib.Path(archive).as_posix(), "--", member], stdout=stream, check=True)
            if is_notice:
                if output.stat().st_size:
                    count += 1
                else:
                    output.unlink()
            else:
                # shortcut: MSYS2 source packages nest upstream archives once; extend if a package changes format.
                count += copy_source_notices(output, pathlib.Path(destination) / f"{index}-upstream", tar_tool, nested=False)
    if nested:
        count += copy_git_source_notices(archive, destination, tar_tool, names, notice)
    return count


def windows_utf8_manifest(binary):
    kits = pathlib.Path(os.environ["ProgramFiles(x86)"]) / "Windows Kits/10/bin"
    tools = sorted(kits.glob("*/x64/mt.exe"), reverse=True)
    if not tools:
        raise ValueError("Windows SDK manifest tool is missing")
    with tempfile.TemporaryDirectory() as temporary:
        manifest = pathlib.Path(temporary) / "application.manifest"
        command = [str(tools[0]), "-nologo", "-inputresource:" + str(binary) + ";#1", "-out:" + str(manifest)]
        extracted = subprocess.run(command, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if extracted.returncode == 0:
            document = ET.parse(manifest)
        elif extracted.returncode == 31 and "did not contain a resource section" in extracted.stdout:
            # Swift's raw CLI has no manifest; create only the code-page declaration.
            document = ET.ElementTree(ET.Element("{urn:schemas-microsoft-com:asm.v1}assembly", manifestVersion="1.0"))
        else:
            raise subprocess.CalledProcessError(extracted.returncode, command, output=extracted.stdout)
        root = document.getroot()
        namespace = "{urn:schemas-microsoft-com:asm.v3}"
        application = root.find(namespace + "application")
        if application is None:
            application = ET.SubElement(root, namespace + "application")
        settings = application.find(namespace + "windowsSettings")
        if settings is None:
            settings = ET.SubElement(application, namespace + "windowsSettings")
        codepage = "{http://schemas.microsoft.com/SMI/2019/WindowsSettings}activeCodePage"
        node = settings.find(codepage)
        if node is None:
            node = ET.SubElement(settings, codepage)
        node.text = "UTF-8"
        document.write(manifest, encoding="utf-8", xml_declaration=True)
        subprocess.run([str(tools[0]), "-nologo", "-manifest", str(manifest),
                        "-outputresource:" + str(binary) + ";#1"], check=True)


def linux_dependencies(binary):
    text = run("ldd", str(binary))
    if "not found" in text:
        raise ValueError("Unresolved runtime dependency: " + text)
    # The target is Ubuntu 24.04; its loader and glibc remain operating-system components.
    system = re.compile(r"^(?:ld-linux-.*|lib(?:c|m|dl|pthread|rt|resolv|util|anl)\.so\..*)$")
    return [pathlib.Path(p) for p in re.findall(r"(?:=>\s+)?(/[^\s]+)", text)
            if not system.match(pathlib.Path(p).name)]


def windows_dependencies(binary, objdump, search):
    names = re.findall(r"DLL Name:\s*(\S+)", run(str(objdump), "-p", str(binary)), re.I)
    dependencies = []
    for name in names:
        found = next((folder / name for folder in search if (folder / name).is_file()), None)
        if found:
            dependencies.append(found)
        elif not (name.lower().startswith(("api-ms-win-", "ext-ms-win-")) or
                  (pathlib.Path(os.environ["SystemRoot"]) / "System32" / name).is_file()):
            raise ValueError("Unresolved Windows dependency: " + name)
        elif name.lower().startswith(("msvcp", "vcruntime", "concrt")):
            raise ValueError("Missing redistributable Microsoft runtime: " + name)
    return dependencies


def collect(binary, destination, source_directory):
    system = platform.system()
    if system not in ("Linux", "Windows"):
        raise ValueError("Collect on the native Windows/Linux build host")
    binary, destination = pathlib.Path(binary).resolve(), pathlib.Path(destination).resolve()
    source_directory = pathlib.Path(source_directory).resolve()
    destination.mkdir(parents=True, exist_ok=False)
    source_directory.mkdir(parents=True, exist_ok=False)
    for folder in ["bin", "lib", "fonts", "licenses"]:
        (destination / folder).mkdir()
    configuration = subprocess.run([shutil.which("ffmpeg"), "-buildconf"], text=True,
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=True).stdout
    if "--enable-nonfree" in configuration:
        raise ValueError("Refusing a non-redistributable FFmpeg build")
    packages, files = {}, []
    target = json.loads(run("swift", "-print-target-info"))
    assert "6.1.2" in target["compilerVersion"], target
    swift_dirs = [pathlib.Path(p).resolve() for p in target["paths"]["runtimeLibraryPaths"]]
    if system == "Windows":
        swift_dirs += [pathlib.Path(shutil.which("swift")).resolve().parent]
        msys = pathlib.Path(os.environ["MSYS2_LOCATION"])
        ucrt = msys / "ucrt64"
        pacman, objdump = msys / "usr/bin/pacman.exe", ucrt / "bin/objdump.exe"
        swift_dirs += [pathlib.Path(p) for p in os.environ["PATH"].split(";") if "swift" in p.lower()]
        crt = [p for base in [pathlib.Path(os.environ.get("ProgramFiles", "C:/Program Files")),
                              pathlib.Path(os.environ.get("ProgramFiles(x86)", "C:/Program Files (x86)"))]
               for p in base.glob("Microsoft Visual Studio/2022/*/VC/Redist/MSVC/*/x64/Microsoft.VC*.CRT")]
        search = [ucrt / "bin", *swift_dirs, *crt]
        seeds = [ucrt / "bin" / n for n in ["ffmpeg.exe", "ffprobe.exe", "libcairo-2.dll", "libpangocairo-1.0-0.dll"]]
        dependencies = lambda p: windows_dependencies(p, objdump, search)
        fonts = ucrt / "share/fonts/TTF"
    else:
        seeds = [pathlib.Path(shutil.which(n)) for n in ["ffmpeg", "ffprobe"]]
        cache = run("ldconfig", "-p")
        for name in ["libcairo.so.2", "libpangocairo-1.0.so.0"]:
            seeds.append(pathlib.Path(re.search(r"\b" + re.escape(name) + r"\s+.*?=>\s+(\S+)", cache)[1]))
        dependencies = linux_dependencies
        fonts = pathlib.Path("/usr/share/fonts/truetype/dejavu")
        shutil.copytree("/usr/share/common-licenses", destination / "licenses/common")

    def provider(path):
        if system == "Windows" and path.name.lower().startswith(("msvcp", "vcruntime", "concrt")):
            return "Microsoft-VC-Runtime"
        if any(path.resolve().is_relative_to(p) for p in swift_dirs):
            return "Swift"
        if system == "Windows":
            if any(path.is_relative_to(p) for p in crt):
                return "Microsoft-VC-Runtime"
            query = run(str(pacman), "-Qqo", "/" + path.relative_to(msys).as_posix()).splitlines()[0]
            if query not in packages:
                info = run(str(pacman), "-Qi", query)
                version = re.search(r"^Version\s*:\s*(\S+)", info, re.M)[1]
                desc = (msys / "var/lib/pacman/local" / (query + "-" + version) / "desc").read_text()
                base = re.search(r"%BASE%\n([^\n]+)", desc)
                base = base[1] if base else re.sub(r"^mingw-w64-ucrt-x86_64-", "mingw-w64-", query)
                packages[query] = {"version": version, "source": base + "-" + version,
                                   "license": re.search(r"^Licenses\s*:\s*(.+)", info, re.M)[1]}
                paths = run(str(pacman), "-Qlq", query).splitlines()
                for f in paths:
                    if "/share/licenses/" in f and not f.endswith("/"):
                        local = pathlib.Path(f) if pathlib.Path(f).exists() else msys / f.lstrip("/")
                        if local.is_file():
                            dest = destination / "licenses" / query / f.split("/share/licenses/", 1)[1]
                            dest.parent.mkdir(parents=True, exist_ok=True)
                            shutil.copy2(local, dest)
            return query
        for candidate in [path, path.resolve(), pathlib.Path(str(path).replace("/usr/lib/", "/lib/")),
                          pathlib.Path("/usr" + str(path))]:
            try:
                query = run("dpkg-query", "-S", str(candidate)).split(": ", 1)[0]
                break
            except subprocess.CalledProcessError:
                pass
        else:
            raise ValueError("Unknown Linux library owner: " + str(path))
        if query not in packages:
            source, source_version, version = run("dpkg-query", "-W", "-f=${source:Package}\t${source:Version}\t${Version}", query).split("\t")
            packages[query] = {"version": version, "source": source + "=" + source_version}
            shutil.copy2(pathlib.Path("/usr/share/doc") / query.split(":")[0] / "copyright",
                         destination / "licenses" / (query.replace(":", "_") + ".copyright"))
        return query

    seen, queue = set(), [binary, *seeds]
    while queue:
        path = queue.pop()
        key = str(path.resolve()).lower() if system == "Windows" else str(path.resolve())
        if key in seen:
            continue
        seen.add(key)
        queue.extend(dependencies(path))
        folder = "bin" if system == "Windows" or path in [binary, *seeds[:2]] else "lib"
        name = ("overlay.exe" if system == "Windows" else "overlay") if path == binary else path.name
        output = destination / folder / name
        if output.exists() and digest(output) != digest(path):
            raise ValueError("Conflicting runtime libraries: " + name)
        shutil.copy2(path, output)
        # Read imports from original binaries before adding resources to the packaged copies.
        if system == "Windows" and (path == binary or path in seeds[:2]):
            windows_utf8_manifest(output)
        files.append({"path": output.relative_to(destination).as_posix(), "sha256": digest(output),
                      "provider": "DataLayer-CLI" if path == binary else provider(path)})
        if len(files) % 25 == 0:
            print(f"Collected {len(files)} runtime files", flush=True)
    font_files = sorted(fonts.glob("DejaVu*.ttf"))
    if not font_files:
        raise ValueError("Missing DejaVu fonts")
    for path in font_files:
        shutil.copy2(path, destination / "fonts" / path.name)
        provider(path)
    (destination / "fonts.conf").write_text(FONT_CONFIG, encoding="utf-8")
    for repo, license in [("swift", "LICENSE.txt"), ("swift-corelibs-foundation", "LICENSE"),
                          ("swift-corelibs-libdispatch", "LICENSE"), ("swift-foundation", "LICENSE.md"),
                          ("swift-foundation-icu", "LICENSE.md")]:
        download(f"https://raw.githubusercontent.com/swiftlang/{repo}/{SWIFT_TAG}/{license}",
                 destination / "licenses" / (repo + ".txt"))
    if system == "Windows":
        # Preserve the redistribution terms of the app-local Microsoft CRT, if used.
        if any(f["provider"] == "Microsoft-VC-Runtime" for f in files):
            license = destination / "licenses/Microsoft-VC-Runtime.docx"
            download_vc_runtime_license(license)
            with zipfile.ZipFile(license) as archive:
                text = ET.fromstring(archive.read("word/document.xml"))
                ns = {"w": "http://schemas.openxmlformats.org/wordprocessingml/2006/main"}
                paragraphs = ["".join(p.itertext()) for p in text.findall(".//w:p", ns)]
                license.with_suffix(".txt").write_text("\n".join(paragraphs), encoding="utf-8")
        index = urllib.request.urlopen("https://repo.msys2.org/mingw/sources/", timeout=120).read().decode()
        for package in packages.values():
            name = next((package["source"] + suffix for suffix in [".src.tar.zst", ".src.tar.gz", ".src.tar.xz"]
                         if '"' + package["source"] + suffix + '"' in index), None)
            if name is None:
                raise ValueError("No matching MSYS2 source archive: " + package["source"])
            if not (source_directory / name).exists():
                download("https://repo.msys2.org/mingw/sources/" + name, source_directory / name)
            package["source_archive"] = name
        for name, package in packages.items():
            notices = destination / "licenses" / name
            if not any(p.is_file() for p in notices.rglob("*")):
                copied = copy_source_notices(source_directory / package["source_archive"], notices,
                                             msys / "usr/bin/bsdtar.exe")
                if not copied:
                    raise ValueError("Missing upstream license documents: " + name)
                print(f"Recovered {copied} source license documents for {name}", flush=True)
            package["license_documents"] = [p.relative_to(destination).as_posix()
                                             for p in sorted(notices.rglob("*")) if p.is_file()]
        subprocess.run([str(ucrt / "bin/gcc.exe"), "-municode", "-static-libgcc", "-Os",
                        str(ROOT / "scripts/portable_launcher.c"), "-o", str(destination / "launcher.exe")], check=True)
    else:
        subprocess.run(["apt-get", "source", "--download-only", *sorted({p["source"] for p in packages.values()})],
                       cwd=source_directory, check=True)
        (destination / "launcher").write_text(LINUX_LAUNCHER, encoding="utf-8")
        (destination / "launcher").chmod(0o755)
    manifest = {"platform": system, "swift": "6.1.2", "files": files, "packages": packages,
                "build_binary_sha256": digest(binary),
                "windows_manifest_change": "Executable resources set activeCodePage UTF-8; codec and renderer code are unchanged." if system == "Windows" else None,
                "sources": [{"file": p.name, "sha256": digest(p)} for p in sorted(source_directory.iterdir()) if p.is_file()]}
    (destination / "DEPENDENCIES.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    shutil.copy2(destination / "DEPENDENCIES.json", source_directory / "DEPENDENCIES.json")
    recipes = source_directory / "repack"
    recipes.mkdir()
    for name in ["collect_portable_runtime.py", "portable_launcher.c", "package_portable_release.py"]:
        shutil.copy2(ROOT / "scripts" / name, recipes / name)
    shutil.copy2(ROOT / "LICENSE", recipes / "LICENSE")
    print(f"Collected {len(files)} runtime files from {len(packages)} packages.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("binary")
    parser.add_argument("runtime")
    parser.add_argument("sources")
    args = parser.parse_args()
    collect(args.binary, args.runtime, args.sources)
