"""Build and verify the APK using the version declared in pubspec.yaml."""

import argparse
import base64
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from typing import NamedTuple
from zipfile import BadZipFile, ZipFile


ROOT = Path(__file__).resolve().parents[1]
APPLICATION_ID = "com.quant.terminal.quant_mobile_app"
DEBUG_APPLICATION_ID = APPLICATION_ID + ".debug"
UPDATE_SETTINGS = (
    "ANDROID_UPDATE_APPLICATION_ID",
    "ANDROID_PREVIOUS_VERSION_CODE",
    "ANDROID_SIGNING_CERT_SHA256",
)
SIGNING_SETTINGS = (
    "ANDROID_KEYSTORE_BASE64",
    "ANDROID_KEYSTORE_PASSWORD",
    "ANDROID_KEY_ALIAS",
    "ANDROID_KEY_PASSWORD",
)


class ApkInfo(NamedTuple):
    package: str
    code: int
    version: str
    certificate: str
    min_sdk: int
    abis: tuple


def source_version():
    native = "android/app/src/main/java/com/quant/terminal/quant_mobile_app"
    files = (
        "scripts/ApkSigningCertificate.java",
        "lib/widgets/scrollable_navigation.dart",
        "lib/market/index_catalog.dart",
        "lib/account/account_page.dart",
        "lib/account/local_broker_controller.dart",
        native + "/LocalOrderSafety.java",
        native + "/LocalBrokerAssist.java",
        "android/app/src/main/res/xml/local_broker_accessibility.xml",
        "android/app/src/main/res/values/local_broker_strings.xml",
        "android/gradle/wrapper/gradle-wrapper.jar",
    )
    missing = [name for name in files if not (ROOT / name).is_file()]
    if missing:
        raise ValueError("Incomplete source checkout. Include these files:\n  " + "\n  ".join(missing))
    pubspec = (ROOT / "pubspec.yaml").read_text(encoding="utf-8")
    match = re.search(r"^version:[ \t]*(\d+\.\d+\.\d+)\+([1-9]\d*)[ \t]*$", pubspec, re.M)
    if not match or int(match[2]) > 2100000000:
        raise ValueError("Set version: X.Y.Z+N (1 <= N <= 2100000000) in pubspec.yaml.")
    return match[1], int(match[2])


def android_tools(environment):
    sdk = environment.get("ANDROID_HOME") or environment.get("ANDROID_SDK_ROOT")
    if not sdk and os.name == "nt":
        sdk = str(Path(environment.get("LOCALAPPDATA", "")) / "Android" / "Sdk")
    def version_key(path):
        return tuple(int(part) for part in path.name.split("."))
    versions = (Path(sdk or "") / "build-tools").glob("*")
    stable = sorted((p for p in versions if re.fullmatch(r"\d+\.\d+\.\d+", p.name)),
                    key=version_key, reverse=True)
    aapt_name = "aapt.exe" if os.name == "nt" else "aapt"
    for folder in stable:
        aapt, jar = folder / aapt_name, folder / "lib/apksigner.jar"
        if aapt.is_file() and jar.is_file():
            return str(aapt.resolve()), str(jar.resolve())
    raise ValueError("Install Android SDK Build Tools (aapt and lib/apksigner.jar) and set ANDROID_HOME.")


def check_apk_container(apk, *, require_flutter=False):
    try:
        with ZipFile(apk) as archive:
            names = set(archive.namelist())
            if "AndroidManifest.xml" not in names:
                if any(name.lower().endswith(".apk") for name in names):
                    raise ValueError("这是包含 APK 的外层压缩包。请先解压，再打开里面的 .apk 文件。")
                raise ValueError("文件缺少 AndroidManifest.xml，无法作为 Android APK 安装。")
            with archive.open("AndroidManifest.xml") as manifest:
                if manifest.read(4) != b"\x03\x00\x08\x00":
                    raise ValueError("AndroidManifest.xml 不是已编译的 Android 清单。")
            if apk.suffix.lower() != ".apk":
                raise ValueError("文件内容为 APK，但文件名后缀不是 .apk。请核对下载文件名。")
            if require_flutter:
                if "classes.dex" not in names:
                    raise ValueError("构建产物缺少 Android 应用代码 classes.dex。")
                with archive.open("classes.dex") as dex:
                    if not re.fullmatch(rb"dex\n[0-9]{3}\x00", dex.read(8)):
                        raise ValueError("构建产物中的 classes.dex 格式无效。")
                engines = sorted(name for name in names if re.fullmatch(r"lib/[^/]+/libflutter\.so", name))
                if not engines:
                    raise ValueError("构建产物缺少 Flutter 运行库。")
                for name in engines:
                    with archive.open(name) as library:
                        if library.read(4) != b"\x7fELF":
                            raise ValueError("APK 中的原生库格式无效：" + name)
    except BadZipFile as error:
        raise ValueError("文件不是完整的 APK，下载可能中断或保存成了网页。") from error


def apk_identity(apk, tools, environment, *, require_flutter=False):
    check_apk_container(apk, require_flutter=require_flutter)
    tools = tools or android_tools(environment)
    # Use a relative file name on Windows because aapt can misread a
    # non-ASCII absolute path, such as a Windows user profile directory.
    if os.name == "nt" and not apk.name.isascii():
        with tempfile.TemporaryDirectory(prefix="quant-apk-inspect-") as temporary:
            copy = Path(temporary) / "input.apk"
            shutil.copyfile(apk, copy)
            return read_apk_info(copy, tools, environment)
    return read_apk_info(apk, tools, environment)


def read_apk_info(apk, tools, environment):
    aapt, jar = tools
    manifest = subprocess.check_output(
        [aapt, "dump", "badging", apk.name],
        cwd=apk.parent, env=environment, text=True, encoding="utf-8"
    )
    match = re.search(r"^package: name='([^']+)' versionCode='(\d+)' versionName='([^']*)'", manifest, re.M)
    if not match:
        raise ValueError("Unable to read APK package and version: " + str(apk))
    package_line = manifest[match.start():].splitlines()[0]
    if re.search(r"\bsplit='[^']+'", package_line):
        raise ValueError("该文件是 APK 拆分包，请使用可独立安装的完整 APK。")
    min_sdk = re.search(r"^sdkVersion:'(\d+)'", manifest, re.M)
    if not min_sdk:
        raise ValueError("无法读取 APK 要求的最低 Android 版本。")
    native_code = re.search(r"^native-code: (.+)$", manifest, re.M)
    abis = tuple(re.findall(r"'([^']+)'", native_code[1])) if native_code else ()
    fingerprint = subprocess.check_output(
        [java_tool(environment, "java"), "--class-path", jar,
         str(ROOT / "scripts/ApkSigningCertificate.java"), apk.name],
        cwd=apk.parent, env=environment, text=True, encoding="utf-8"
    ).strip()
    if not re.fullmatch(r"[0-9a-f]{64}", fingerprint):
        raise ValueError("Invalid fingerprint returned by the APK verifier: " + str(apk))
    return ApkInfo(match[1], int(match[2]), match[3], fingerprint, int(min_sdk[1]), abis)


def java_tool(environment, name):
    java_home = environment.get("JAVA_HOME")
    executable = name + ".exe" if os.name == "nt" else name
    return str(Path(java_home) / "bin" / executable) if java_home else executable


def keystore_fingerprint(environment):
    try:
        certificate = subprocess.check_output(
            [java_tool(environment, "keytool"), "-exportcert",
             "-keystore", environment["ANDROID_KEYSTORE_PATH"],
             "-alias", environment["ANDROID_KEY_ALIAS"],
             "-storepass:env", "ANDROID_KEYSTORE_PASSWORD"],
            env=environment, stderr=subprocess.PIPE,
        )
    except (OSError, subprocess.CalledProcessError) as error:
        raise ValueError("无法读取签名证书，请检查构建环境中的 JDK、密钥库密码和别名。") from error
    return hashlib.sha256(certificate).hexdigest()


def apk_details(apk, info):
    digest = hashlib.sha256()
    size = 0
    with apk.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
            size += len(block)
    return (
        f"APK: {apk.name}\n"
        f"Application ID: {info.package}\n"
        f"Version: {info.version} ({info.code})\n"
        f"Minimum Android API: {info.min_sdk}\n"
        f"CPU architectures: {', '.join(info.abis) or 'none'}\n"
        f"File size: {size:,} bytes\n"
        f"File SHA-256: {digest.hexdigest()}\n"
        f"Certificate SHA-256: {info.certificate}\n"
    )


def missing_signing_settings(environment):
    for name in ("KEYSTORE_PATH", "KEYSTORE_PASSWORD", "KEY_ALIAS", "KEY_PASSWORD"):
        if environment.get("QUANT_" + name):
            environment["ANDROID_" + name] = environment["QUANT_" + name]
    present = {key for key in SIGNING_SETTINGS if environment.get(key, "").strip()}
    if environment.get("ANDROID_KEYSTORE_PATH", "").strip():
        present.add("ANDROID_KEYSTORE_BASE64")
    return [key for key in SIGNING_SETTINGS if key not in present]


def require_signing(environment):
    missing = missing_signing_settings(environment)
    if missing:
        raise ValueError("签名缺少配置：" + ", ".join(missing) +
                         "。覆盖更新须使用签署旧版的密钥。")


def resolve_requested_mode(requested, old_apk, environment):
    if requested != "auto":
        return requested
    if old_apk:
        return "update"
    missing = [key for key in UPDATE_SETTINGS if not environment.get(key, "").strip()]
    missing.extend(missing_signing_settings(environment))
    if not missing:
        return "update"
    print("覆盖配置未齐全，本次生成独立测试 APK。缺少 " + ", ".join(missing), flush=True)
    return "debug"


def signing_environment(environment, temporary):
    encoded = environment.pop("ANDROID_KEYSTORE_BASE64", "")
    if encoded and not environment.get("ANDROID_KEYSTORE_PATH"):
        keystore = temporary / "original-signing-key"
        keystore.write_bytes(base64.b64decode("".join(encoded.split()), validate=True))
        environment["ANDROID_KEYSTORE_PATH"] = str(keystore)
    keystore = Path(environment["ANDROID_KEYSTORE_PATH"]).resolve()
    if not keystore.is_file():
        raise ValueError("The configured signing keystore file does not exist.")
    environment["ANDROID_KEYSTORE_PATH"] = str(keystore)


def previous_identity(environment, apk=None, tools=None, *, required=False):
    package = environment.get("ANDROID_UPDATE_APPLICATION_ID", "").strip()
    raw_code = environment.get("ANDROID_PREVIOUS_VERSION_CODE", "").strip()
    fingerprint = environment.get("ANDROID_SIGNING_CERT_SHA256", "").replace(":", "").strip().lower()
    if fingerprint and not re.fullmatch(r"[0-9a-f]{64}", fingerprint):
        raise ValueError("ANDROID_SIGNING_CERT_SHA256 must be the old APK certificate SHA-256.")
    if raw_code and (not re.fullmatch(r"[1-9][0-9]*", raw_code) or int(raw_code) > 2100000000):
        raise ValueError("ANDROID_PREVIOUS_VERSION_CODE must be a valid Android version code.")
    code = int(raw_code) if raw_code else 0
    if apk:
        old = apk_identity(apk, tools, environment)
        old_package, old_code, old_fingerprint = old.package, old.code, old.certificate
        if (package and package != old_package or code and code != old_code or
                fingerprint and fingerprint != old_fingerprint):
            raise ValueError("Configured package, build number or fingerprint differs from the previous APK.")
        return old_package, old_code, old_fingerprint
    if required and not (package and code and fingerprint):
        raise ValueError(
            "覆盖更新需要旧 APK，或在构建平台配置 ANDROID_UPDATE_APPLICATION_ID、"
            "ANDROID_PREVIOUS_VERSION_CODE 和 ANDROID_SIGNING_CERT_SHA256。"
        )
    return package, code, fingerprint


def check_upgrade(package, code, previous):
    old_package, old_code, _ = previous
    if old_package and package != old_package:
        raise ValueError("APK package must match the installed version: " + old_package)
    if code <= old_code:
        raise ValueError(f"pubspec.yaml build number {code} must exceed installed build {old_code}.")


def run():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=("auto", "update", "release", "debug"), default="auto")
    parser.add_argument("--check-source", action="store_true")
    parser.add_argument("--previous-apk", type=Path, help="Previously installed APK for an upgrade check")
    parser.add_argument("--inspect-apk", type=Path, help="Print package, version and signing fingerprint")
    args = parser.parse_args()
    environment = os.environ.copy()
    environment.pop("QUANT_SIGN_DEBUG_UPDATE", None)
    if args.inspect_apk:
        apk = args.inspect_apk.resolve()
        info = apk_identity(apk, None, environment)
        print(apk_details(apk, info), end="")
        return
    name, code = source_version()
    print("Source version: {}+{}".format(name, code), flush=True)
    if args.check_source:
        return

    tools = android_tools(environment) if args.previous_apk else None
    old_apk = args.previous_apk.resolve() if args.previous_apk else None
    requested_mode = resolve_requested_mode(args.mode, old_apk, environment)
    update = requested_mode == "update"
    if update:
        previous = previous_identity(environment, old_apk, tools, required=True)
        package = previous[0]
        if package not in (APPLICATION_ID, DEBUG_APPLICATION_ID):
            raise ValueError("Unknown Quant Terminal package: " + package)
        check_upgrade(package, code, previous)
        require_signing(environment)
        mode = "debug" if package == DEBUG_APPLICATION_ID else "release"
        if mode == "debug":
            environment["QUANT_SIGN_DEBUG_UPDATE"] = "1"
    else:
        mode = requested_mode
        if mode == "release":
            require_signing(environment)
        package = APPLICATION_ID if mode == "release" else DEBUG_APPLICATION_ID
        previous = (previous_identity(environment, old_apk, tools)
                    if old_apk else ("", 0, ""))
        check_upgrade(package, code, previous)
    print("APK build mode: {} -> {}".format(args.mode, mode), flush=True)
    expected_certificate = previous[2]
    upgrade_verified = all(previous)

    with tempfile.TemporaryDirectory(prefix="quant-apk-") as temporary:
        if update or mode == "release":
            signing_environment(environment, Path(temporary))
            if expected_certificate and keystore_fingerprint(environment) != expected_certificate:
                raise ValueError("构建密钥的证书与旧 APK 不匹配。请使用签署已安装版本的原密钥。")
        else:
            environment.pop("ANDROID_KEYSTORE_BASE64", None)
        tools = tools or android_tools(environment)

        flutter = shutil.which("flutter")
        if not flutter:
            raise ValueError("Flutter is not on PATH.")
        subprocess.run([flutter, "build", "apk", "--" + mode,
                        "--build-name=" + name, "--build-number=" + str(code)],
                       cwd=ROOT, env=environment, check=True)
        source = ROOT / "build/app/outputs/flutter-apk" / ("app-" + mode + ".apk")
        actual = apk_identity(source, tools, environment, require_flutter=True)
        if actual[:3] != (package, code, name):
            raise ValueError("Built APK package/version differs from the intended package/version.")
        if expected_certificate and actual.certificate != expected_certificate:
            raise ValueError("Built APK signature differs from the existing APK. Do not uninstall the old app.")
        output = ROOT / "build/verified-apk"
        output.mkdir(parents=True, exist_ok=True)
        label = "quant-terminal-{}+{}-{}".format(name, code, mode)
        if upgrade_verified:
            label += "-update"
        artifact = output / (label + ".apk")
        shutil.copy2(source, artifact)
        summary = apk_details(artifact, actual)
        if upgrade_verified:
            summary += f"Upgrade verified from: {package} ({previous[1]})\n"
        elif mode == "debug" and not expected_certificate:
            summary += "Standalone debug APK (upgrade compatibility unverified).\n"
        (output / (label + ".txt")).write_text(summary, encoding="utf-8")
        print(summary, end="")
        if environment.get("GITHUB_OUTPUT"):
            with open(environment["GITHUB_OUTPUT"], "a", encoding="utf-8") as handle:
                handle.write("artifact={}\napk=build/verified-apk/{}.apk\nmetadata=build/verified-apk/{}.txt\n".format(
                    label, label, label
                ))
                handle.write(f"upgrade_verified={str(upgrade_verified).lower()}\n")
                handle.write(f"apk_mode={mode}\n")


if __name__ == "__main__":
    try:
        run()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
