"""App icon + DMG packaging contract tests. Skips gracefully off macOS."""

import plistlib
import os
import re
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

from scripts import release_candidate


ROOT = Path(__file__).resolve().parents[1]
ICONSET = ROOT / "mlx-mac" / "mlx-mac" / "Assets.xcassets" / "AppIcon.appiconset"
MAKEFILE = (ROOT / "Makefile").read_text(encoding="utf-8")
INFO_PLIST = ROOT / "mlx-mac" / "mlx-mac" / "Info.plist"
SWIFT_SOURCES = ROOT / "mlx-mac" / "mlx-mac"
DISPLAY_NAME = "MLX Workbench"

REQUIRED_SIZES = {
    "icon_16x16.png": 16,
    "icon_16x16@2x.png": 32,
    "icon_32x32.png": 32,
    "icon_32x32@2x.png": 64,
    "icon_128x128.png": 128,
    "icon_128x128@2x.png": 256,
    "icon_256x256.png": 256,
    "icon_256x256@2x.png": 512,
    "icon_512x512.png": 512,
    "icon_512x512@2x.png": 1024,
}


def png_width(path):
    # PNG IHDR: width is bytes 16-20 big-endian.
    data = path.read_bytes()[:24]
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    return int.from_bytes(data[16:20], "big")


class AppIconTests(unittest.TestCase):
    def test_appiconset_carries_every_macos_size(self):
        for filename, size in REQUIRED_SIZES.items():
            with self.subTest(icon=filename):
                path = ICONSET / filename
                self.assertTrue(path.is_file(), f"missing {filename}")
                self.assertEqual(png_width(path), size, filename)

    def test_contents_json_references_all_files(self):
        contents = (ICONSET / "Contents.json").read_text(encoding="utf-8")
        for filename in REQUIRED_SIZES:
            self.assertIn(filename, contents)
        # No dangling references to files that do not exist.
        for match in re.findall(r'"filename"\s*:\s*"([^"]+)"', contents):
            self.assertTrue((ICONSET / match).is_file(), match)

    def test_icon_source_is_checked_in(self):
        svg = (ROOT / "mlx-mac" / "assets" / "app-icon.svg").read_text(encoding="utf-8")
        # The master is the squircle style: 824pt rounded rect on a 1024 canvas.
        self.assertIn('rx="185"', svg)
        self.assertIn("1024", svg)


class DmgTargetTests(unittest.TestCase):
    def test_ci_requires_a_developer_id_identity_before_building(self):
        workflow = (ROOT / ".github/workflows/signed-dmg.yml").read_text()
        self.assertIn("- name: Import Developer ID certificate", workflow)
        step = workflow.split("- name: Import Developer ID certificate", 1)[1].split("- name:", 1)[0]
        script = textwrap.dedent(step.split("run: |\n", 1)[1])
        self.assertIn("- name: Remove signing credentials", workflow)
        cleanup = workflow.split("- name: Remove signing credentials", 1)[1].split("- name:", 1)[0]
        self.assertIn("if: always()", cleanup)
        cleanup_script = textwrap.dedent(cleanup.split("run: |\n", 1)[1])
        self.assertLess(workflow.index("- name: Import Developer ID certificate"),
                        workflow.index("- name: Build, sign and notarize"))
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            security = root / "security"
            security.write_text('#!/bin/bash\nprintf "%s\\n" "$1" >> "$CALLS"\n'
                                'if [[ "$1" == "create-keychain" ]]; then touch "$4"; fi\n'
                                'if [[ "$1" == "delete-keychain" ]]; then rm "$2"; fi\n'
                                'if [[ "$1" == "find-identity" ]]; then printf "%s\\n" "$IDENTITIES"; fi\n')
            security.chmod(0o755)
            cases = [
                ("", "", "", False, False),
                ("cDEy", "", "", False, False),
                ("", "password", "", False, False),
                ("invalid!", "password", "", False, False),
                ("cDEy", "password", '  1) ' + 'A' * 40 + ' "Apple Development: Example (TEAM123456)"', False, True),
                ("cDEy", "password", '  1) ' + 'A' * 40 + ' "Developer ID Application: Example (OTHER12345)"', False, True),
                ("cDEy", "password", '  1) ' + 'A' * 40 + ' "Developer ID Application: Example (TEAM123456)" (CSSMERR_TP_CERT_EXPIRED)', False, True),
                ("cDEy", "password", '  1) ' + 'A' * 40 + ' "Developer ID Application: Example (TEAM123456)"', True, True),
                ("cDEy", "password", '\n'.join('  1) ' + c * 40 + ' "Developer ID Application: Example (TEAM123456)"' for c in ("A", "B")), False, True),
            ]
            for index, (certificate, password, identities, accepted, imported) in enumerate(cases):
                with self.subTest(case=index):
                    calls = root / f"calls-{index}"
                    runner_temp = root / f"runner-{index}"
                    runner_temp.mkdir()
                    env = {**os.environ, "PATH": f"{root}:{os.environ['PATH']}",
                           "RUNNER_TEMP": str(runner_temp), "GITHUB_ENV": str(root / f"env-{index}"),
                           "DEVELOPER_TEAM": "TEAM123456", "CALLS": str(calls),
                           "IDENTITIES": identities, "DEVELOPER_ID_P12_BASE64": certificate,
                           "DEVELOPER_ID_P12_PASSWORD": password}
                    result = subprocess.run(["/bin/bash", "-c", script], env=env,
                                            capture_output=True, text=True)
                    self.assertEqual(result.returncode == 0, accepted, result.stderr + result.stdout)
                    environment_file = root / f"env-{index}"
                    exported = environment_file.read_text() if environment_file.exists() else ""
                    if accepted:
                        self.assertIn("DEVELOPER_ID_IDENTITY=" + "A" * 40 + "\n", exported)
                    else:
                        self.assertNotIn("DEVELOPER_ID_IDENTITY=", exported)
                    commands = calls.read_text().splitlines() if calls.exists() else []
                    self.assertEqual("import" in commands, imported)
                    self.assertNotIn(password if password else "unused", result.stdout + result.stderr)
                    keychain = runner_temp / "mlx-signing.keychain-db"
                    api_key = runner_temp / "AuthKey.p8"
                    api_key.touch()
                    result = subprocess.run(["/bin/bash", "-c", cleanup_script],
                                            env={**env, "SIGNING_KEYCHAIN": str(keychain)},
                                            capture_output=True, text=True)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    for credential in (keychain, api_key, runner_temp / "DeveloperID.p12"):
                        self.assertFalse(credential.exists(), credential)

    def test_makefile_has_dmg_target_wired_to_release_build(self):
        for phrase in (
            "dmg: $(if $(DEVELOPER_TEAM),build-swift-devid,build-swift-dist)",
            "hdiutil create",
            "-format UDZO",
            "DMG_VOLUME",
            "DEVELOPER_TEAM",
        ):
            self.assertIn(phrase, MAKEFILE)

    def test_dmg_app_is_compiled_without_the_source_path(self):
        for name in ("build-swift-dist", "build-swift-devid"):
            target = MAKEFILE.split(f"\n{name}:", 1)[1].split("\n\n", 1)[0]
            self.assertIn("-configuration Release", target)
            self.assertIn("-DMLX_WORKBENCH_DISTRIBUTION", target)
            self.assertIn("ENABLE_CODE_COVERAGE=NO", target)
            self.assertIn("DEPLOYMENT_POSTPROCESSING=YES", target)
            self.assertIn("arm64", target)
        self.assertIn('ditto "$(MLX_DIST_APP)"', MAKEFILE)

    def test_developer_id_dmg_ships_the_notarized_stapled_export(self):
        target = MAKEFILE.split("\nbuild-swift-devid:", 1)[1].split("\n\n", 1)[0]
        for phrase in (
            'DEVELOPMENT_TEAM="$(DEVELOPER_TEAM)" CODE_SIGN_STYLE=Manual',
            'CODE_SIGN_IDENTITY="$(DEVELOPER_ID_IDENTITY)"',
            "method -string developer-id",
            'teamID -string "$(DEVELOPER_TEAM)"',
            "destination -string upload",
            "-exportArchive",
            "-exportNotarizedApp",
            'xcrun stapler validate "$(MLX_DIST_NOTARIZED)"',
        ):
            self.assertIn(phrase, target)
        recipe = MAKEFILE.split("\ndmg: ", 1)[1].split("\n\n", 1)[0]
        notarized_branch = recipe.split('if [ -n "$(DEVELOPER_TEAM)" ]; then', 1)[1].split("else", 1)[0]
        self.assertIn('ditto "$(MLX_DIST_NOTARIZED)"', notarized_branch)
        # Re-signing would invalidate the notarization ticket.
        self.assertNotIn("codesign", notarized_branch)

    def test_distribution_builds_stamp_the_identity_the_updater_compares(self):
        with INFO_PLIST.open("rb") as handle:
            info = plistlib.load(handle)
        self.assertEqual(info["MLXWorkbenchCommit"], "$(MLX_WORKBENCH_COMMIT)")
        self.assertEqual(info["MLXWorkbenchChannel"], "$(MLX_WORKBENCH_CHANNEL)")
        self.assertIn(
            "DIST_IDENTITY  = MLX_WORKBENCH_COMMIT=$(DIST_COMMIT) MLX_WORKBENCH_CHANNEL=$(DMG_CHANNEL)",
            MAKEFILE,
        )
        for name in ("build-swift-dist", "build-swift-devid"):
            target = MAKEFILE.split(f"\n{name}:", 1)[1].split("\n\n", 1)[0]
            self.assertIn("$(DIST_IDENTITY)", target)
        # The updater matches nightly assets by name and commit.
        self.assertIn("mlx-workbench-nightly-$(DIST_COMMIT)", MAKEFILE)

    def test_api_auth_is_reserved_for_notarization(self):
        target = MAKEFILE.split("\nbuild-swift-devid:", 1)[1].split("\n\n", 1)[0]
        self.assertEqual(target.count("$(XCODE_AUTH)"), 2)
        self.assertNotIn("-allowProvisioningUpdates", target)
        self.assertIn('-authenticationKeyPath "$(ASC_KEY_PATH)"', MAKEFILE)

    def test_signed_dmg_workflow_publishes_what_the_updater_reads(self):
        workflow = (ROOT / ".github" / "workflows" / "signed-dmg.yml").read_text(encoding="utf-8")
        for phrase in (
            "types: [published]",
            "workflow_dispatch:",
            "permissions: {}",
            "secrets.ASC_KEY_P8",
            "secrets.ASC_KEY_ID",
            "secrets.ASC_ISSUER_ID",
            'make dmg DEVELOPER_TEAM="$DEVELOPER_TEAM" DMG_CHANNEL="$BUILD_CHANNEL"',
            'certificate leaf[subject.OU] = "\'"$DEVELOPER_TEAM"\'" and notarized',
            'xcrun stapler validate "$app"',
            "gh release create nightly",
            "--prerelease",
            'gh release upload "$TAG" "$DMG" --repo',
            'capture("^mlx-workbench-nightly-(?<c>[0-9a-f]+)[.]dmg$")',
        ):
            self.assertIn(phrase, workflow)
        # The key file never outlives the job.
        cleanup = workflow.split("- name: Remove signing credentials", 1)[1]
        self.assertIn("if: always()", cleanup)
        self.assertIn('"$RUNNER_TEMP/AuthKey.p8"', cleanup)

    def test_signed_candidate_target_is_immutable_and_uses_release_packaging(self):
        workflow = (ROOT / ".github/workflows/signed-dmg.yml").read_text()
        target = workflow.split("- name: Resolve the build target", 1)[1].split("- name:", 1)[0]
        script = textwrap.dedent(target.split("run: |\n", 1)[1])
        commit = "1" * 40
        cases = [("candidate", commit, {"ref": commit, "tag": "", "build_channel": "release"}),
                 ("release", "", {"ref": "refs/tags/v3.2.1", "tag": "v3.2.1", "build_channel": "release"}),
                 ("nightly", "", {"ref": "refs/heads/main", "tag": "nightly", "build_channel": "nightly"})]
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "output"
            for channel, revision, expected in cases:
                with self.subTest(channel=channel):
                    output.write_text("")
                    env = dict(os.environ, CHANNEL=channel, CANDIDATE_COMMIT=revision,
                               RELEASE_TAG="v3.2.1", GITHUB_OUTPUT=str(output))
                    subprocess.run(["bash", "-c", script], env=env, check=True, capture_output=True, timeout=5)
                    self.assertEqual(dict(line.split("=", 1) for line in output.read_text().splitlines()), expected)
            for invalid in ["main", "abc", "a" * 40 + "\nref=main"]:
                env = dict(os.environ, CHANNEL="candidate", CANDIDATE_COMMIT=invalid, GITHUB_OUTPUT=str(output))
                result = subprocess.run(["bash", "-c", script], env=env, capture_output=True, timeout=5)
                self.assertNotEqual(result.returncode, 0)
            for channel in ("nightly", "release"):
                with self.subTest(candidate_commit_with_channel=channel):
                    output.write_text("")
                    env = dict(os.environ, CHANNEL=channel, CANDIDATE_COMMIT=commit,
                               RELEASE_TAG="v3.2.1", GITHUB_OUTPUT=str(output))
                    result = subprocess.run(["bash", "-c", script], env=env, capture_output=True, timeout=5)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(b"candidate_commit requires channel=candidate", result.stderr)
                    self.assertEqual(output.read_text(), "")
        signing_source = (SWIFT_SOURCES / "Services/ReleaseUpdater.swift").read_text()
        configured_team = re.search(r'static let teamIdentifier = "([A-Z0-9]{10})"', signing_source)
        self.assertIsNotNone(configured_team)
        self.assertIn(f"DEVELOPER_TEAM: {configured_team.group(1)}", workflow)
        self.assertIn(f'certificate leaf[subject.OU] = "{configured_team.group(1)}"', release_candidate.DISK_IMAGE_REQUIREMENT)
        upload = workflow.split("- name: Retain unpublished candidate", 1)[1].split("- name:", 1)[0]
        self.assertIn("include-hidden-files: true", upload)
        paths = [line.strip() for line in upload.split("path: |\n", 1)[1]
                 .split("if-no-files-found:", 1)[0].splitlines() if line.strip()]
        self.assertEqual(paths, ["${{ steps.verify.outputs.dmg }}",
                                 ".run/release-candidate/**/acceptance.json"])

    def test_nightly_builds_only_on_demand_and_only_for_app_changes(self):
        workflow = (ROOT / ".github" / "workflows" / "signed-dmg.yml").read_text(encoding="utf-8")
        triggers = workflow.split("\non:", 1)[1].split("\npermissions:", 1)[0]
        self.assertNotIn("schedule:", triggers)
        self.assertNotIn("push:", triggers)
        self.assertIn(
            'git diff --quiet "$published" HEAD -- mlx-mac vendor/mlx-agent Makefile', workflow
        )

    def test_source_path_literal_is_compiled_out_of_distribution_builds(self):
        hits = []
        for path in sorted(SWIFT_SOURCES.rglob("*.swift")):
            text = path.read_text(encoding="utf-8")
            if re.search(r"#file(Path)?\b", text):
                hits.append(path.relative_to(ROOT).as_posix())
        self.assertEqual(hits, ["mlx-mac/mlx-mac/Services/WorkbenchPython.swift"])
        source = (SWIFT_SOURCES / "Services" / "WorkbenchPython.swift").read_text(encoding="utf-8")
        self.assertEqual(len(re.findall(r"#file(Path)?\b", source)), 1)
        guarded = re.search(
            r"#if MLX_WORKBENCH_DISTRIBUTION\n(.*?)#else\n(.*?)#endif", source, re.S
        )
        self.assertIsNotNone(guarded)
        self.assertNotIn("#file", guarded.group(1))
        self.assertIn("#file", guarded.group(2))

    @unittest.skipUnless(Path("/usr/bin/hdiutil").exists(), "Requires macOS disk image tools.")
    def test_macos_unsigned_image_is_rejected_before_installation(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "source"
            source.mkdir()
            (source / "sample").write_bytes(bytes(1024 * 1024))
            dmg = root / "unsigned.dmg"
            subprocess.run(["hdiutil", "create", "-quiet", "-srcfolder", str(source), "-format", "UDZO",
                            "-fs", "HFS+J", str(dmg)], check=True, timeout=60)
            with self.assertRaises(subprocess.CalledProcessError) as error:
                release_candidate.verify_disk_image(dmg)
            self.assertEqual(error.exception.cmd[0], "codesign")

    def test_dmg_target_is_declared_phony(self):
        lines = MAKEFILE.splitlines()
        phony = ""
        for index, line in enumerate(lines):
            if line.startswith(".PHONY:"):
                phony = line
                while phony.rstrip().endswith("\\"):
                    phony = phony.rstrip()[:-1]
                    index += 1
                    phony += " " + lines[index]
                break
        self.assertRegex(phony, r"\bdmg\b")

    def test_dmg_output_is_gitignored(self):
        entries = (ROOT / ".gitignore").read_text(encoding="utf-8").splitlines()
        self.assertIn("/.release/", entries)

    def test_dmg_ships_the_app_under_the_display_name(self):
        self.assertRegex(MAKEFILE, r"(?m)^DMG_VOLUME\s*:=\s*MLX Workbench\s*$")
        self.assertRegex(MAKEFILE, r"(?m)^DMG_APP\s*:=\s*MLX Workbench\.app\s*$")
        self.assertIn('"$(DMG_DIR)/stage/$(DMG_APP)"', MAKEFILE)
        self.assertNotIn("stage/mlx-workbench.app", MAKEFILE)


class AppNameTests(unittest.TestCase):
    def test_bundle_names_are_the_display_name(self):
        with INFO_PLIST.open("rb") as handle:
            info = plistlib.load(handle)
        self.assertEqual(info["CFBundleName"], DISPLAY_NAME)
        self.assertEqual(info["CFBundleDisplayName"], DISPLAY_NAME)
        # Executable and bundle id stay put: defaults, login items and the
        # updater's relaunch of Bundle.main.bundleURL depend on them.
        self.assertEqual(info["CFBundleExecutable"], "mlx-workbench")
        self.assertEqual(info["CFBundleIdentifier"], "com.cavi.mlxworkbench")

    def test_ui_labels_use_the_display_name(self):
        label = re.compile(
            r'(?:Button|Text|Label|MenuBarExtra|Window|WindowGroup)\(\s*"([^"]*)"'
            r'|messageText\s*=\s*"([^"]*)"'
        )
        offenders = []
        for path in sorted(SWIFT_SOURCES.rglob("*.swift")):
            lines = path.read_text(encoding="utf-8").splitlines()
            for number, line in enumerate(lines, 1):
                for match in label.finditer(line):
                    text = match.group(1) or match.group(2) or ""
                    # "the mlx-workbench checkout" names the repository.
                    if "mlx-workbench" in text.replace("mlx-workbench checkout", ""):
                        offenders.append(f"{path.relative_to(ROOT)}:{number}: {text}")
        self.assertEqual(offenders, [])


if __name__ == "__main__":
    unittest.main()
