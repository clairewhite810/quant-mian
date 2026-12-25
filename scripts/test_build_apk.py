import contextlib
import hashlib
import io
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile

import build_apk


class UpgradeBuildTest(unittest.TestCase):
    fingerprint = "a" * 64

    def run_upgrade(self, package, *, code=122, actual_fingerprint=None,
                    keystore_fingerprint=None,
                    previous_apk=False, supply_signing=True,
                    requested_mode="update", expect_update=True):
        mode = "debug" if package == build_apk.DEBUG_APPLICATION_ID else "release"
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            apk = root / "build/app/outputs/flutter-apk" / f"app-{mode}.apk"
            apk.parent.mkdir(parents=True)
            apk.write_bytes(b"built apk")
            signing_key = root / "existing-key"
            signing_key.write_bytes(b"key")
            workflow_output = root / "workflow-output.txt"
            environment = {"GITHUB_OUTPUT": str(workflow_output)}
            if supply_signing:
                environment.update(
                    ANDROID_KEYSTORE_PATH=str(signing_key),
                    ANDROID_KEYSTORE_PASSWORD="fixture",
                    ANDROID_KEY_ALIAS="fixture",
                    ANDROID_KEY_PASSWORD="fixture",
                )
            arguments = ["build_apk.py", "--mode", requested_mode]
            if previous_apk:
                arguments.extend(["--previous-apk", str(root / "old.apk")])
            elif code is not None:
                environment.update(
                    ANDROID_UPDATE_APPLICATION_ID=package,
                    ANDROID_PREVIOUS_VERSION_CODE=str(code),
                    ANDROID_SIGNING_CERT_SHA256=self.fingerprint,
                )

            def identity(path, _tools, _environment, **options):
                if path.name == "old.apk":
                    return build_apk.ApkInfo(package, code, "1.0.6", self.fingerprint, 24, ("arm64-v8a",))
                self.assertTrue(options.get("require_flutter"))
                return build_apk.ApkInfo(
                    package, 123, "1.0.7", actual_fingerprint or self.fingerprint, 24, ("arm64-v8a",),
                )

            with contextlib.ExitStack() as stack:
                stack.enter_context(patch.dict(os.environ, environment, clear=True))
                stack.enter_context(patch("sys.argv", arguments))
                stack.enter_context(patch.object(build_apk, "ROOT", root))
                stack.enter_context(patch.object(build_apk, "source_version", return_value=("1.0.7", 123)))
                stack.enter_context(patch.object(build_apk, "android_tools", return_value=("aapt", "apksig")))
                stack.enter_context(patch.object(build_apk, "apk_identity", side_effect=identity))
                stack.enter_context(patch.object(
                    build_apk, "keystore_fingerprint",
                    return_value=keystore_fingerprint or self.fingerprint,
                ))
                stack.enter_context(patch.object(build_apk.shutil, "which", return_value="flutter"))
                flutter = stack.enter_context(patch.object(build_apk.subprocess, "run"))
                stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
                try:
                    build_apk.run()
                except ValueError as error:
                    self.assertEqual(list((root / "build/verified-apk").glob("*")), [])
                    return str(error), flutter.called

                positional, keywords = flutter.call_args
                self.assertIn(f"--{mode}", positional[0])
                signing = keywords["env"]
                self.assertEqual(signing.get("QUANT_SIGN_DEBUG_UPDATE"),
                                 "1" if mode == "debug" and expect_update else None)
                if expect_update:
                    self.assertEqual(signing["ANDROID_KEYSTORE_PATH"], str(signing_key))
                report = next((root / "build/verified-apk").glob("*.txt"))
                self.assertEqual(report.stem.endswith("-update"), expect_update)
                self.assertIn(
                    f"upgrade_verified={str(expect_update).lower()}",
                    workflow_output.read_text(encoding="utf-8").splitlines(),
                )
                return report.read_text(encoding="utf-8"), flutter.called

    def test_formal_update_checks_separately_configured_baseline(self):
        report, built = self.run_upgrade(build_apk.APPLICATION_ID)
        self.assertTrue(built)
        self.assertIn("1.0.7 (123)", report)
        self.assertIn("Minimum Android API: 24", report)
        self.assertIn("CPU architectures: arm64-v8a", report)
        self.assertRegex(report, r"File SHA-256: [a-f0-9]{64}")
        self.assertIn(f"Upgrade verified from: {build_apk.APPLICATION_ID} (122)", report)

    def test_debug_update_uses_old_package_and_supplied_keystore(self):
        report, built = self.run_upgrade(build_apk.DEBUG_APPLICATION_ID, previous_apk=True)
        self.assertTrue(built)
        self.assertIn(f"Upgrade verified from: {build_apk.DEBUG_APPLICATION_ID} (122)", report)

    def test_rejects_other_signing_certificates_without_exporting(self):
        error, built = self.run_upgrade(build_apk.DEBUG_APPLICATION_ID, actual_fingerprint="b" * 64)
        self.assertTrue(built)
        self.assertIn("signature differs", error)

    def test_wrong_keystore_is_rejected_before_flutter_runs(self):
        error, built = self.run_upgrade(
            build_apk.DEBUG_APPLICATION_ID, previous_apk=True, keystore_fingerprint="b" * 64,
        )
        self.assertFalse(built)
        self.assertIn("构建密钥的证书与旧 APK 不匹配", error)

    def test_signing_preflight_hashes_public_certificate(self):
        environment = {
            "ANDROID_KEYSTORE_PATH": "keystore",
            "ANDROID_KEY_ALIAS": "fixture",
            "ANDROID_KEYSTORE_PASSWORD": "test secret",
        }
        with patch.object(build_apk.subprocess, "check_output", return_value=b"certificate") as fetch:
            digest = build_apk.keystore_fingerprint(environment)
        args, kwargs = fetch.call_args
        self.assertEqual(digest, hashlib.sha256(b"certificate").hexdigest())
        self.assertIn("-exportcert", args[0])
        self.assertNotIn(environment["ANDROID_KEYSTORE_PASSWORD"], args[0])
        self.assertEqual(kwargs["env"], environment)

    def test_rejects_same_or_lower_build_before_building(self):
        for code in (123, 124):
            with self.subTest(code=code):
                error, built = self.run_upgrade(build_apk.APPLICATION_ID, code=code)
                self.assertFalse(built)
                self.assertIn("must exceed", error)

    def test_update_requires_old_identity_and_key(self):
        error, built = self.run_upgrade(build_apk.APPLICATION_ID, code=None)
        self.assertFalse(built)
        self.assertIn("覆盖更新需要旧 APK", error)
        error, built = self.run_upgrade(build_apk.DEBUG_APPLICATION_ID, supply_signing=False)
        self.assertFalse(built)
        self.assertIn("签名缺少配置", error)

    def test_default_auto_builds_standalone_when_update_settings_are_missing(self):
        for code, signing in ((None, False), (None, True), (122, False)):
            with self.subTest(code=code, signing=signing):
                report, built = self.run_upgrade(
                    build_apk.DEBUG_APPLICATION_ID, code=code, supply_signing=signing,
                    requested_mode="auto", expect_update=False,
                )
                self.assertTrue(built)
                self.assertIn("Standalone debug APK", report)

    def test_default_auto_verifies_update_when_configured(self):
        report, built = self.run_upgrade(
            build_apk.DEBUG_APPLICATION_ID, requested_mode="auto",
        )
        self.assertTrue(built)
        self.assertIn("Upgrade verified from:", report)

    def test_fresh_release_can_start_a_new_signing_identity(self):
        report, built = self.run_upgrade(
            build_apk.APPLICATION_ID, code=124, actual_fingerprint="b" * 64,
            requested_mode="release", expect_update=False,
        )
        self.assertTrue(built)
        self.assertIn("Certificate SHA-256: " + "b" * 64, report)
        self.assertNotIn("Upgrade verified from:", report)


class ApkContainerTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.apk = Path(temp.name) / "installer.apk"

    def write_zip(self, files):
        with ZipFile(self.apk, "w") as archive:
            for name, data in files.items():
                archive.writestr(name, data)

    def test_archive_disguised_as_apk_is_recognized_before_using_android_sdk(self):
        self.write_zip({"quant-terminal.apk": b"inner file"})
        with self.assertRaisesRegex(ValueError, "外层压缩包"):
            build_apk.apk_identity(self.apk, None, {})

    def test_truncated_or_html_file_is_recognized(self):
        self.apk.write_bytes(b"<!doctype html>")
        with self.assertRaisesRegex(ValueError, "不是完整的 APK"):
            build_apk.check_apk_container(self.apk)

    def test_manifest_must_be_binary(self):
        self.write_zip({"AndroidManifest.xml": b"<manifest/>"})
        with self.assertRaisesRegex(ValueError, "不是已编译"):
            build_apk.check_apk_container(self.apk)

    def test_built_apk_must_include_app_and_flutter_engine(self):
        files = {"AndroidManifest.xml": b"\x03\x00\x08\x00",
                 "classes.dex": b"dex\n035\x00"}
        self.write_zip(files)
        with self.assertRaisesRegex(ValueError, "缺少 Flutter"):
            build_apk.check_apk_container(self.apk, require_flutter=True)
        files["lib/arm64-v8a/libflutter.so"] = b"not ELF"
        self.write_zip(files)
        with self.assertRaisesRegex(ValueError, "原生库格式无效"):
            build_apk.check_apk_container(self.apk, require_flutter=True)
        files["lib/arm64-v8a/libflutter.so"] = b"\x7fELF"
        self.write_zip(files)
        build_apk.check_apk_container(self.apk, require_flutter=True)

    def test_split_package_is_reported_before_signature_check(self):
        self.write_zip({"AndroidManifest.xml": b"\x03\x00\x08\x00"})
        badging = "package: name='example.app' versionCode='1' versionName='1' split='config.arm64_v8a'\n"
        with patch.object(build_apk.subprocess, "check_output", return_value=badging) as read:
            with self.assertRaisesRegex(ValueError, "APK 拆分包"):
                build_apk.apk_identity(self.apk, ("aapt", "apksigner.jar"), {})
        self.assertEqual(read.call_count, 1)


if __name__ == "__main__":
    unittest.main()
