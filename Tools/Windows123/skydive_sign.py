# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
"""Sign a user-owned development build on Windows without sending credentials to CI."""
import argparse
import datetime as dt
import getpass
import hashlib
import os
from pathlib import Path
import plistlib
import re
import secrets
import stat
import struct
import subprocess
import sys
import tempfile
import zipfile

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization as ser
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.hazmat.primitives.serialization import pkcs7
from cryptography.x509.oid import NameOID, ExtendedKeyUsageOID

HERE = Path(__file__).resolve().parent
PRIVATE = Path(os.environ.get("LOCALAPPDATA", str(Path.home()))) / "SkydiveSigning"
KEY = "developer.encrypted.pem"
REQ = "developer.certSigningRequest"
BUILD = "123"
IPA = "Skydive-zh-Hans-" + BUILD + "-EmbeddedVPN-unsigned.ipa"
HASH = "1e0c75790bac5d509ae602b10ec907178ab894fadde705801c4757e5539f5d65"
RC_HASH = "4763d9e8a66a01a5cff91ad77071ec8a7032f2ebd103ba78fccddab397bb5dea"
ROOT = "Payload/CellUseDemo.app"
EXT = "com.apple.developer.networking.networkextension"
PACKET = "packet-tunnel-provider"
PARTS = {"app": ("", ""), "tunnel": ("PlugIns/GlideTunnel.appex", ".tunnel"),
         "activity": ("PlugIns/SkydiveActivity.appex", ".activity")}


class CheckError(Exception):
    pass


def require(ok, message):
    if not ok:
        raise CheckError(message)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def key_material(mail, password):
    require(3 <= len(mail) <= 120 and mail.isascii() and re.fullmatch(r"[^@\s]+@[^@\s]+", mail), "请输入有效的邮箱。")
    require(12 <= len(password) <= 256, "密码请用 12 至 256 字节，建议使用密码管理器。")
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    subject = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "Skydive Development"),
                         x509.NameAttribute(NameOID.EMAIL_ADDRESS, mail)])
    req = x509.CertificateSigningRequestBuilder().subject_name(subject).sign(key, hashes.SHA256())
    return (key.private_bytes(ser.Encoding.PEM, ser.PrivateFormat.PKCS8, ser.BestAvailableEncryption(password)),
            req.public_bytes(ser.Encoding.PEM))


def create(folder):
    require(not (folder / KEY).exists() and not (folder / REQ).exists(),
            "此目录已有密钥或请求文件。没有覆盖。若已创建，请继续申请证书和描述文件。")
    mail = input("开发者邮箱（仅写入提交给 Apple 的 CSR） ").strip()
    first = getpass.getpass("设置本机私钥密码（至少 12 字节，不是 Apple 账号密码） ")
    require(first == getpass.getpass("请重复新密码 "), "两次密码不一致。")
    key, req = key_material(mail, first.encode("utf-8"))
    for name, data in ((KEY, key), (REQ, req)):
        with (folder / name).open("xb") as out:
            out.write(data)
    print("已生成密钥和签名请求。只向 Apple 上传 " + REQ + "。请单独加密备份私钥并妥善保管密码。")


def decode_profile(data):
    # Read Apple-issued profile metadata for preflight only. The copy embedded
    # into the app is byte-for-byte original. iOS verifies Apple CMS trust.
    require(0 < len(data) < 4_000_000 and data[0] == 0x30, "描述文件格式错误。")
    start = data.find(b"<?xml")
    end = data.find(b"</plist>", start)
    require(start >= 0 and end > start, "请下载 Apple 开发描述文件原件。")
    return plistlib.loads(data[start:end+8])


def validate(profiles, cert, now):
    require(cert.not_valid_before_utc <= now < cert.not_valid_after_utc, "开发证书尚未生效或已经过期。")
    require(ExtendedKeyUsageOID.CODE_SIGNING in cert.extensions.get_extension_for_class(x509.ExtendedKeyUsage).value,
            "证书用途不是代码签名。")
    team = cert.subject.get_attributes_for_oid(NameOID.ORGANIZATIONAL_UNIT_NAME)[0].value
    require(re.fullmatch("[A-Z0-9]{10}", team), "无法确定开发团队。")
    require(cert.subject.get_attributes_for_oid(NameOID.COMMON_NAME)[0].value.startswith(("Apple Development:", "iPhone Developer:")),
            "请使用 Apple Development 开发证书。")
    author = cert.public_bytes(ser.Encoding.DER)
    devices = None
    root = ""
    result = {}
    for name, (_, suffix) in PARTS.items():
        p = profiles[name]
        label = name + ".mobileprovision "
        require(p["ExpirationDate"].replace(tzinfo=dt.timezone.utc) > now and
                p["CreationDate"].replace(tzinfo=dt.timezone.utc) <= now, label + "未生效或过期。")
        require("iOS" in p["Platform"] and team in p["TeamIdentifier"], label + "平台或团队不匹配。")
        require(author in p["DeveloperCertificates"], label + "未包含所选证书。")
        allowed = p["Entitlements"]
        require(allowed.get("get-task-allow") is True and
                allowed.get("com.apple.developer.team-identifier") == team, label + "请使用 iOS App Development 类型。")
        ids = {s.lower() for s in p.get("ProvisionedDevices", []) if s}
        devices = ids if devices is None else devices & ids
        require(devices, "三份描述文件必须包含同一台 iPhone。")
        identifier = allowed["application-identifier"]
        prefix, sep, bundle = identifier.partition(".")
        require(sep and prefix in p["ApplicationIdentifierPrefix"] and re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", bundle),
                label + "需要明确的 App ID，不能使用通配符。")
        if name == "app":
            root = bundle
        require(bundle == root + suffix, label + "包名应为主应用标识" + (("加 " + suffix) if suffix else "") + "。")
        entitled = {"application-identifier": identifier, "com.apple.developer.team-identifier": team, "get-task-allow": True}
        groups = allowed.get("keychain-access-groups", [])
        if identifier in groups or prefix + ".*" in groups:
            entitled["keychain-access-groups"] = [identifier]
        if name != "activity":
            require(PACKET in allowed.get(EXT, []), label + "缺少 Network Extensions 的 Packet Tunnel 权限。")
            entitled[EXT] = [PACKET]
        result[name] = entitled
    return root, result, devices


def signed_info(path, expected, cert=None):
    buf = path.read_bytes()
    require(struct.unpack_from("<II", buf) == (0xfeedfacf, 0x0100000c), "需要 iPhone arm64 文件。")
    off = 32
    for _ in range(struct.unpack_from("<I", buf, 16)[0]):
        cmd, n = struct.unpack_from("<II", buf, off)
        if cmd == 29:
            begin, length = struct.unpack_from("<II", buf, off+8)
            s = buf[begin:begin+length]
            require(struct.unpack_from(">I", s)[0] == 0xfade0cc0, "找不到签名数据。")
            blobs = {}
            for i in range(struct.unpack_from(">I", s, 8)[0]):
                slot, pos = struct.unpack_from(">II", s, 12+i*8)
                size = struct.unpack_from(">I", s, pos+4)[0]
                blobs[slot] = s[pos+8:pos+size]
            require(0 in blobs, "缺少 CodeDirectory。")
            if expected is not None:
                require(5 in blobs and 7 in blobs and plistlib.loads(blobs[5]) == expected,
                        path.name + " 签名权限不匹配。请核对工具版本。")
            else:
                require(5 not in blobs and 7 not in blobs, "框架不应继承主应用权限。")
            if cert is not None:
                require(cert in pkcs7.load_der_pkcs7_certificates(blobs[65536]), "签名证书不匹配。")
            return
        off += n
    raise CheckError("可执行文件未签名。")


def prepare(src, tmp, root, entitlements, raw):
    # Caller has already checked the release SHA256.
    with zipfile.ZipFile(src) as z:
        require(all(i.filename.startswith(ROOT+"/") and ".." not in Path(i.filename).parts and
                    not stat.S_ISLNK(i.external_attr >> 16) for i in z.infolist()), "安装包目录异常。")
        z.extractall(tmp)
    app = tmp / ROOT
    args = []
    for name, (rel, suffix) in PARTS.items():
        unit = app / rel
        path = unit / "Info.plist"
        info = plistlib.loads(path.read_bytes())
        require(info["CFBundleVersion"] == BUILD and info["CFBundleIdentifier"] == "com.skyphone.rockettrial" + suffix,
                "请使用对应构建的 EmbeddedVPN 原始安装包。")
        info["CFBundleIdentifier"] = root + suffix
        if not suffix:
            info["BGTaskSchedulerPermittedIdentifiers"] = [root + ".probe.*"]
            for entry in info.get("CFBundleURLTypes", []):
                if entry.get("CFBundleURLName") == "com.skyphone.rockettrial.reply":
                    entry["CFBundleURLName"] = root + ".reply"
        path.write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
        (unit / "embedded.mobileprovision").write_bytes(raw[name])
        filename = name + ".plist"
        (tmp / filename).write_bytes(plistlib.dumps(entitlements[name]))
        args.extend(["--entitlements-xml-file", (str(Path(rel)) + ":" if rel else "") + filename])
    return args


def sign_command(rc, tmp, args, pem):
    command = [str(rc), "sign", "--timestamp-url", "none", *args, "--pem-file"]
    if os.name != "nt":
        run = subprocess.run([*command, "/dev/stdin", ROOT], cwd=tmp, input=pem,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=240)
        code = run.returncode
    else:
        # rcodesign reads the path with std::fs::read. Keep unencrypted key
        # material in RAM and send it only to this exact child process.
        import ctypes as c
        import time
        from ctypes import wintypes as w
        api = c.WinDLL("kernel32", use_last_error=True)
        api.CreateNamedPipeW.restype = w.HANDLE
        api.CreateNamedPipeW.argtypes = [w.LPCWSTR, w.DWORD, w.DWORD, w.DWORD,
                                        w.DWORD, w.DWORD, w.DWORD, c.c_void_p]
        api.ConnectNamedPipe.argtypes = [w.HANDLE, c.c_void_p]
        api.GetNamedPipeClientProcessId.argtypes = [w.HANDLE, c.POINTER(w.DWORD)]
        api.WriteFile.argtypes = [w.HANDLE, c.c_void_p, w.DWORD, c.POINTER(w.DWORD), c.c_void_p]
        api.CloseHandle.argtypes = [w.HANDLE]
        api.FlushFileBuffers.argtypes = [w.HANDLE]
        name = r"\\.\pipe\skydive-" + secrets.token_hex(20)
        # Outbound, first instance, byte mode, nonblocking, local clients only.
        h = api.CreateNamedPipeW(name, 0x80002, 0x09, 1, 65536, 0, 0, None)
        require(h not in (None, c.c_void_p(-1).value), "无法创建本机签名管道。")
        proc = None
        try:
            proc = subprocess.Popen([*command, name, ROOT], cwd=tmp, stdin=subprocess.DEVNULL,
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            deadline = time.monotonic() + 20
            while not api.ConnectNamedPipe(h, None):
                err = c.get_last_error()
                if err == 535:
                    break
                require(err == 536 and time.monotonic() < deadline and proc.poll() is None,
                        "签名程序未连接到本机管道。请核对系统架构和运行库。")
                time.sleep(0.025)
            pid, written = w.DWORD(), w.DWORD()
            require(api.GetNamedPipeClientProcessId(h, c.byref(pid)) and pid.value == proc.pid,
                    "本机管道客户端身份不匹配，已终止。")
            buf = c.create_string_buffer(pem)
            require(len(pem) < 65536 and api.WriteFile(h, buf, len(pem), c.byref(written), None)
                    and written.value == len(pem) and api.FlushFileBuffers(h), "向签名程序传递凭据失败。")
            api.CloseHandle(h)
            h = None
            code = proc.wait(timeout=240)
        finally:
            if h:
                api.CloseHandle(h)
            if proc and proc.poll() is None:
                proc.kill()
                proc.wait()
    require(code == 0, "本机签名工具返回错误 " + str(code) + "。请确认工具完整、权限和证书有效。")


def credentials(tmp, key, cert):
    return cert.public_bytes(ser.Encoding.PEM) + key.private_bytes(
        ser.Encoding.PEM, ser.PrivateFormat.PKCS8, ser.NoEncryption())


def verify_and_pack(tmp, dest, entitlements, raw, cert):
    app = tmp / ROOT
    executables = set()
    for name, (rel, _) in PARTS.items():
        unit = app / rel
        require((unit/"embedded.mobileprovision").read_bytes() == raw[name], "描述文件发生变化。")
        exe = unit / plistlib.loads((unit/"Info.plist").read_bytes())["CFBundleExecutable"]
        signed_info(exe, entitlements[name], cert)
        require((unit/"_CodeSignature"/"CodeResources").is_file(), "缺少资源签名。")
        executables.add(exe)
    for unit in (app/"Frameworks").glob("*.framework"):
        exe = unit / plistlib.loads((unit/"Info.plist").read_bytes())["CFBundleExecutable"]
        signed_info(exe, None, cert)
        executables.add(exe)
    with zipfile.ZipFile(dest, "x", compression=zipfile.ZIP_DEFLATED, compresslevel=5) as z:
        for f in sorted((tmp/"Payload").rglob("*")):
            if f.is_file():
                item = zipfile.ZipInfo.from_file(f, f.relative_to(tmp).as_posix())
                item.create_system = 3
                item.external_attr = (stat.S_IFREG | (0o755 if f in executables else 0o644)) << 16
                z.writestr(item, f.read_bytes(), compress_type=zipfile.ZIP_DEFLATED)
    with zipfile.ZipFile(dest) as z:
        require(z.testzip() is None, "输出压缩包未通过完整性验证。")


def sign(folder):
    rc = HERE / "runtime" / "rcodesign.exe"
    package = HERE / IPA
    require(rc.is_file() and digest(rc) == RC_HASH, "请重新解压完整的原始 Windows 工具包。")
    require(package.is_file() and digest(package) == HASH, "请将对应版本的未签名 EmbeddedVPN 安装包放在脚本旁，检查 SHA-256。")
    required = [KEY, "developer.cer", *(n + ".mobileprovision" for n in PARTS)]
    require(all((folder/p).is_file() for p in required), "开发资料目录需包含 " + "、".join(required))
    cert = x509.load_der_x509_certificate((folder/"developer.cer").read_bytes())
    raw = {n: (folder/(n+".mobileprovision")).read_bytes() for n in PARTS}
    root, entitlements, devices = validate({k: decode_profile(v) for k,v in raw.items()}, cert, dt.datetime.now(dt.timezone.utc))
    print("三份描述文件共授权", len(devices), "台设备。请确认含你的 iPhone。")
    key = ser.load_pem_private_key((folder/KEY).read_bytes(), getpass.getpass("本机私钥密码 ").encode("utf-8"))
    require(key.public_key().public_numbers() == cert.public_key().public_numbers(), "开发证书和本机 CSR 不匹配。")
    dest = folder / ("Skydive-" + BUILD + "-Development-" + dt.datetime.now().strftime("%Y%m%d-%H%M%S") + ".ipa")
    with tempfile.TemporaryDirectory(dir=folder) as name:
        tmp = Path(name)
        args = prepare(package, tmp, root, entitlements, raw)
        sign_command(rc, tmp, args, credentials(tmp, key, cert))
        verify_and_pack(tmp, tmp/"new.ipa", entitlements, raw, cert)
        require(not dest.exists(), "输出已存在，请稍后重试。")
        (tmp/"new.ipa").rename(dest)
    (folder / "signed-123.txt").write_text(dest.name + "\n" + digest(dest) + "\n", encoding="utf-8")
    print("本地签名并检查各组件完成。Apple 证书链、描述文件和设备最终由 iOS 验证。")
    print(dest.name)
    print("SHA-256", digest(dest))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["csr", "sign", "folder"])
    action = parser.parse_args().command
    PRIVATE.mkdir(exist_ok=True, mode=0o700, parents=True)
    print("开发资料目录为", PRIVATE)
    if action == "csr":
        create(PRIVATE)
    if action == "sign":
        sign(PRIVATE)
    if os.name == "nt":
        os.startfile(str(PRIVATE))


if __name__ == "__main__":
    try:
        main()
    except CheckError as exc:
        print("未完成。", str(exc), file=sys.stderr)
        sys.exit(1)
    except (ValueError, OSError, KeyError, IndexError, x509.ExtensionNotFound, TypeError, struct.error, subprocess.TimeoutExpired):
        print("未完成。请检查密码、文件名、证书、描述文件以及磁盘空间。请勿发送私钥或账号信息。", file=sys.stderr)
        sys.exit(1)
