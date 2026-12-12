#!/usr/bin/env python3
"""Keep accepted Apple appearance differences distinct from release regressions."""
import contextlib
import hashlib
import io
import json
import os
import pathlib
import shutil
import subprocess
import tarfile
import tempfile
import unittest
import urllib.error
import zipfile
import xml.etree.ElementTree as ET
from unittest.mock import patch

import compare_export_fixture as comparison
import package_portable_release as packaging
import collect_portable_runtime as runtime


class ReleaseChecks(unittest.TestCase):
    def testWindowsLicenseRetriesOnlyForbiddenAndChecksBothDownloads(self):
        url = runtime.VC_RUNTIME_LICENSE_URL
        terms = b"expected license attachment"

        def curl(args, *, check):
            self.assertTrue(check)
            self.assertEqual((args[0], args[-1]), ("curl", url))
            self.assertIn("--fail", args)
            pathlib.Path(args[args.index("--output") + 1]).write_bytes(terms)

        with tempfile.TemporaryDirectory() as directory, \
             patch.object(runtime, "VC_RUNTIME_LICENSE_SHA256", hashlib.sha256(terms).hexdigest()), \
             patch.object(runtime.urllib.request, "urlopen") as request, \
             patch.object(runtime.subprocess, "run", side_effect=curl) as retry:
            path = pathlib.Path(directory) / "Microsoft-VC-Runtime.docx"
            request.return_value = io.BytesIO(b"unexpected response")
            with self.assertRaisesRegex(ValueError, "checksum mismatch"):
                runtime.download_vc_runtime_license(path)
            self.assertFalse(path.exists())
            request.side_effect = urllib.error.HTTPError(url, 404, "Not found", {}, None)
            with self.assertRaises(urllib.error.HTTPError):
                runtime.download_vc_runtime_license(path)
            retry.assert_not_called()
            request.side_effect = urllib.error.HTTPError(url, 403, "Forbidden", {}, None)
            runtime.download_vc_runtime_license(path)
            retry.assert_called_once()
            self.assertEqual(path.read_bytes(), terms)
            with patch.object(runtime, "VC_RUNTIME_LICENSE_SHA256", "0" * 64):
                with self.assertRaisesRegex(ValueError, "checksum mismatch"):
                    runtime.download_vc_runtime_license(path)
            self.assertEqual(path.read_bytes(), terms)

    def testGitMirrorNoticesUseThePinnedCommitOrTagInsteadOfHead(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            repository = root / "mirror"
            env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
            env.update(GIT_AUTHOR_NAME="Test", GIT_AUTHOR_EMAIL="test@example.invalid",
                       GIT_COMMITTER_NAME="Test", GIT_COMMITTER_EMAIL="test@example.invalid")
            def git(*args, data=None):
                return subprocess.check_output(["git", "--git-dir=" + str(repository), *args], input=data, env=env, stderr=subprocess.PIPE).decode().strip()
            subprocess.run(["git", "init", "--bare", "--template=", str(repository)], env=env,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True)
            blob = git("hash-object", "-w", "--stdin", data=b"Original pinned terms")
            tree = git("mktree", data=f"100644 blob {blob}\tCOPYING\n".encode())
            pinned = git("commit-tree", tree, data=b"Original version\n")
            blob = git("hash-object", "-w", "--stdin", data=b"Different HEAD terms")
            tree = git("mktree", data=f"100644 blob {blob}\tCOPYING\n".encode())
            current = git("commit-tree", tree, "-p", pinned, data=b"Newer version\n")
            git("update-ref", "refs/heads/master", current)
            git("update-ref", "refs/tags/v1", pinned)
            git("gc", "--prune=now")
            for revision in ["commit=" + pinned, "tag=v1"]:
                info = root / ".SRCINFO"
                info.write_text("source = mirror::git+https://example.invalid/source#" + revision + "\n")
                archive = root / "mirror.tar.gz"
                with tarfile.open(archive, "w:gz") as source:
                    source.add(info, arcname="package/.SRCINFO")
                    source.add(repository, arcname="package/mirror")
                destination = root / revision.replace("=", "-")
                self.assertEqual(runtime.copy_source_notices(archive, destination, shutil.which("bsdtar") or shutil.which("tar")), 1)
                self.assertEqual([p.read_text() for p in destination.rglob("*") if p.is_file()], ["Original pinned terms"])

    def testSourceNoticesIncludeNestedArchivesWithoutWritingTheirPaths(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            upstream = root / "upstream.tar.gz"
            with tarfile.open(upstream, "w:gz") as source:
                for name, content in [("project/COPYING.GPLv3", b"Complete GPL text"),
                                      ("project/LICENSE", b"Original copyright and terms"),
                                      ("project/program.c", b"Not a notice")]:
                    info = tarfile.TarInfo(name)
                    info.size = len(content)
                    source.addfile(info, io.BytesIO(content))
            archive = root / "package.tar.gz"
            with tarfile.open(archive, "w:gz") as source:
                source.add(upstream, arcname="package/source.tar.gz")
            destination = root / "notices"
            self.assertEqual(runtime.copy_source_notices(archive, destination, shutil.which("bsdtar") or shutil.which("tar")), 2)
            contents = sorted(p.read_text() for p in destination.rglob("*") if p.is_file())
            self.assertEqual(contents, ["Complete GPL text", "Original copyright and terms"])
            with tarfile.open(archive, "w:gz") as source:
                info = tarfile.TarInfo("../../LICENSE")
                info.size = 6
                source.addfile(info, io.BytesIO(b"escape"))
            with self.assertRaisesRegex(ValueError, "Unsafe"):
                runtime.copy_source_notices(archive, destination, shutil.which("bsdtar") or shutil.which("tar"))
            self.assertFalse((root / "LICENSE").exists())

    def compare(self, portable_visual_failure=False, audio_failure=False, fixture_mismatch=False):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            for platform in ["macos", "linux", "windows"]:
                folder = root / ("export-" + platform)
                folder.mkdir()
                (folder / "report.json").write_text(json.dumps({"fixture": platform if fixture_mismatch else "shared"}))

            def score(left, right, alpha=False):
                differs = left.parent.name == "export-macos" or portable_visual_failure
                return {"mean": .98 if differs else 1, "minimum": .97 if differs else 1}

            with patch.object(comparison, "similarity", score), patch.object(comparison, "audio", return_value={
                "correlation": .8 if audio_failure else 1, "rms_delta": 0,
            }), contextlib.redirect_stdout(io.StringIO()):
                result = comparison.compare(root, root / "comparison.json")
            return result, json.loads((root / "comparison.json").read_text())

    def testAppleAppearanceDifferencesAreReportedAndAccepted(self):
        passed, report = self.compare()
        self.assertTrue(passed)
        self.assertEqual(len(report["visual_differences"]), 8)
        self.assertFalse(report["comparisons"]["macos-linux"]["prores-4444"]["visual_parity_required"])
        self.assertTrue(report["comparisons"]["linux-windows"]["prores-4444"]["visual_parity_required"])

    def testPortablePictureAndAlphaDifferencesStillFail(self):
        passed, report = self.compare(portable_visual_failure=True)
        self.assertFalse(passed)
        self.assertIn("linux-windows/prores-4444: Alpha differs", report["failures"])
        self.assertIn("linux-windows/h264: picture differs", report["failures"])

    def testAudioAndInputIdentityRemainHardRequirements(self):
        self.assertFalse(self.compare(audio_failure=True)[0])
        with self.assertRaisesRegex(AssertionError, "different input"):
            self.compare(fixture_mismatch=True)

    def testPortableArchivesContainRuntimeNoticesSourcesAndOriginalExecutable(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            binary = root / "overlay"
            binary.write_bytes(b"test executable")
            binary.chmod(0o755)
            for system in ["Linux", "Windows"]:
                collected = root / (system + "-runtime")
                (collected / "bin").mkdir(parents=True)
                (collected / "licenses").mkdir()
                (collected / "licenses/FFmpeg").write_text("GPL source remains available")
                shutil_binary = collected / "bin" / ("overlay.exe" if system == "Windows" else "overlay")
                shutil_binary.write_bytes(binary.read_bytes())
                if system == "Windows":
                    shutil_binary.write_bytes(binary.read_bytes() + b"manifest")
                (collected / ("launcher.exe" if system == "Windows" else "launcher")).write_bytes(b"launcher")
                sources = root / (system + "-sources")
                sources.mkdir()
                (sources / "ffmpeg.src.tar").write_bytes(b"matching source")
                (collected / "DEPENDENCIES.json").write_text(json.dumps({"platform": system,
                    "build_binary_sha256": runtime.digest(binary),
                    "files": [{"path": shutil_binary.relative_to(collected).as_posix(), "sha256": runtime.digest(shutil_binary)}],
                    "sources": [{"file": "ffmpeg.src.tar", "sha256": runtime.digest(sources / "ffmpeg.src.tar")}]}))
                with patch.object(packaging.platform, "system", return_value=system), patch.object(
                    packaging.platform, "machine", return_value="AMD64"), patch.object(
                    packaging.subprocess, "check_output", side_effect=[b"", "a" * 40]), contextlib.redirect_stdout(io.StringIO()):
                    archive = packaging.package("v0.1.1", binary, root / system, collected, sources)
                digest, name = archive.with_suffix(archive.suffix + ".sha256").read_text().split()
                self.assertEqual(name, archive.name)
                self.assertEqual(digest, hashlib.sha256(archive.read_bytes()).hexdigest())
                if system == "Linux":
                    with tarfile.open(archive) as bundle:
                        members = [m for m in bundle.getmembers() if m.isfile()]
                        self.assertTrue(any(m.name.endswith("runtime/licenses/FFmpeg") for m in members))
                        self.assertTrue(any(m.name.endswith("/docs/INSTALL.zh-CN.md") for m in members))
                        executable = next(m for m in members if m.name.endswith("/runtime/bin/overlay"))
                        self.assertEqual(bundle.extractfile(executable).read(), shutil_binary.read_bytes())
                        source = json.loads(bundle.extractfile(next(m for m in members if m.name.endswith("/SOURCE.json"))).read())
                else:
                    with zipfile.ZipFile(archive) as bundle:
                        self.assertTrue(any(n.endswith("/runtime/bin/overlay.exe") for n in bundle.namelist()))
                        self.assertEqual(bundle.read(next(n for n in bundle.namelist() if n.endswith("/runtime/bin/overlay.exe"))), shutil_binary.read_bytes())
                        source = json.loads(bundle.read(next(n for n in bundle.namelist() if n.endswith("/SOURCE.json"))))
                self.assertEqual(source["revision"], "a" * 40)
                self.assertEqual(source["binary_sha256"], runtime.digest(shutil_binary))
                self.assertEqual(source["build_binary_sha256"], runtime.digest(binary))
                with tarfile.open(archive.parent / source["dependency_sources"]) as bundle:
                    self.assertEqual(bundle.extractfile("dependency-sources/ffmpeg.src.tar").read(), b"matching source")
                with patch.object(packaging.platform, "system", return_value=system), patch.object(
                    packaging.platform, "machine", return_value="AMD64"), patch.object(
                    packaging.subprocess, "check_output", side_effect=[b"", "a" * 40]):
                    with self.assertRaises(FileExistsError):
                        packaging.package("v0.1.1", binary, root / system, collected, sources)
                self.assertEqual(digest, hashlib.sha256(archive.read_bytes()).hexdigest())
                (sources / "ffmpeg.src.tar").write_bytes(b"wrong source")
                with patch.object(packaging.platform, "system", return_value=system), patch.object(
                    packaging.platform, "machine", return_value="AMD64"):
                    with self.assertRaisesRegex(ValueError, "checksum"):
                        packaging.package("v0.1.2", binary, root / system, collected, sources)

    def testMissingDependenciesFailRatherThanUsingIncompleteRelease(self):
        failure=runtime.subprocess.CalledProcessError(1,['dpkg-query'],stderr='no package owner')
        with patch.object(runtime.subprocess,'check_output',side_effect=failure):
            with self.assertRaises(runtime.subprocess.CalledProcessError):
                runtime.run('dpkg-query','-S','/lib/alias.so')
        with patch.object(runtime, "run", return_value="libswiftCore.so => not found"):
            with self.assertRaisesRegex(ValueError, "Unresolved"):
                runtime.linux_dependencies("overlay")
        with patch.object(runtime, "run", return_value="libc.so.6 => /lib/libc.so.6 (0x1)\nlibcairo.so.2 => /lib/libcairo.so.2 (0x2)"):
            self.assertEqual(runtime.linux_dependencies("overlay"), [pathlib.Path("/lib/libcairo.so.2")])

    def testWindowsUnicodeManifestPreservesExistingExecutionPolicy(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            tool = root / "Windows Kits/10/bin/10.0/x64/mt.exe"
            tool.parent.mkdir(parents=True)
            tool.touch()
            calls = []
            def manifest_command(command, **kwargs):
                calls.append(command)
                if any(a.startswith('-out:') for a in command):
                    path = pathlib.Path(next(a[5:] for a in command if a.startswith('-out:')))
                    path.write_text('<assembly xmlns="urn:schemas-microsoft-com:asm.v1"><trustInfo xmlns="urn:schemas-microsoft-com:asm.v3"><security><requestedPrivileges><requestedExecutionLevel level="asInvoker"/></requestedPrivileges></security></trustInfo></assembly>')
                else:
                    document = ET.parse(command[command.index('-manifest')+1])
                    ns={'a':'urn:schemas-microsoft-com:asm.v3','w':'http://schemas.microsoft.com/SMI/2019/WindowsSettings'}
                    self.assertEqual(document.find('.//a:requestedExecutionLevel',ns).get('level'),'asInvoker')
                    self.assertEqual(document.find('.//w:activeCodePage',ns).text,'UTF-8')
                return runtime.subprocess.CompletedProcess(command,0,stdout='')
            with patch.dict(os.environ, {'ProgramFiles(x86)':str(root)}), patch.object(runtime.subprocess,'run',side_effect=manifest_command):
                runtime.windows_utf8_manifest(root/'overlay.exe')
            self.assertEqual(len(calls),2)

    def testWindowsRawExecutableGetsAManifestWithoutNewPrivileges(self):
        with tempfile.TemporaryDirectory() as directory:
            root=pathlib.Path(directory)
            tool=root/'Windows Kits/10/bin/10.0/x64/mt.exe';tool.parent.mkdir(parents=True);tool.touch()
            def manifest_command(command,**kwargs):
                if any(a.startswith('-inputresource:') for a in command):
                    return runtime.subprocess.CompletedProcess(command,31,stdout='The specified image file did not contain a resource section.')
                document=ET.parse(command[command.index('-manifest')+1])
                self.assertIsNone(document.find('.//{urn:schemas-microsoft-com:asm.v3}requestedExecutionLevel'))
                self.assertEqual(document.find('.//{http://schemas.microsoft.com/SMI/2019/WindowsSettings}activeCodePage').text,'UTF-8')
                return runtime.subprocess.CompletedProcess(command,0,stdout='')
            with patch.dict(os.environ,{'ProgramFiles(x86)':str(root)}),patch.object(runtime.subprocess,'run',side_effect=manifest_command):
                runtime.windows_utf8_manifest(root/'overlay.exe')


if __name__ == "__main__":
    unittest.main()
