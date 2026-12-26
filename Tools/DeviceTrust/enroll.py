"""Enroll a new, dedicated iPhone-generated public key through a trusted USB cable.
Never import a pairing file. No IP input, no server, no logging of device data.
Installer supplies the approved signed app identifier and checks the device locally.
"""
import asyncio
import base64
import hashlib
import json
import logging
import time
import uuid
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa
from pymobiledevice3 import ca
from pymobiledevice3.lockdown import SERVICE_PORT, UsbmuxLockdownClient, create_using_usbmux
from pymobiledevice3.service_connection import ServiceConnection
from pymobiledevice3.services.house_arrest import HouseArrestService
from pymobiledevice3.services.installation_proxy import InstallationProxyService
from pymobiledevice3.usbmux import list_devices

DIRECTORY = "/Library/Application Support/SkydiveSetup-v1/"
REQUEST = DIRECTORY + "request.json"
BUILD = "130"

class Halt(Exception):
    pass

def require(condition, reason):
    if not condition:
        raise Halt(reason)

def b64(data):
    return base64.b64encode(data).decode("ascii")

def parse(raw, now):
    require(1 <= len(raw) <= 2048, "请求长度异常")
    doc = json.loads(raw)
    require(set(doc) == {"version", "nonce", "deadline", "publicKey", "proof"} and doc["version"] == 1, "请求格式不匹配")
    token, deadline = doc["nonce"], doc["deadline"]
    require(str(uuid.UUID(token)).upper() == token, "请求编号无效")
    require(type(deadline) is int and 0 < deadline - now <= 260, "请求已过期或设备时间不一致")
    der = base64.b64decode(doc["publicKey"], validate=True)
    pub = serialization.load_der_public_key(der)
    require(isinstance(pub, rsa.RSAPublicKey) and pub.key_size == 2048 and
            pub.public_numbers().e == 65537, "授权公钥格式不正确")
    pub.verify(base64.b64decode(doc["proof"], validate=True),
               f"Skydive-USB-v1|{token}|{deadline}".encode("ascii"),
               padding.PKCS1v15(), hashes.SHA256())
    return token, deadline, pub

def create_request(raw, device_public, identifier, now):
    token, deadline, public = parse(raw, now)
    pub = serialization.load_pem_public_key(device_public)
    require(isinstance(pub, rsa.RSAPublicKey) and pub.key_size >= 2048, "设备公钥不受支持")
    # Ephemeral issuer for this one physical pairing. It never signs another key.
    signer = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    alg = hashes.SHA256()
    root = ca.build_root_certificate(signer, alg)
    client = ca._leaf_certificate_builder(public, root).sign(signer, alg)
    device = ca.build_device_certificate(pub, root, signer, alg)
    host, system = (str(uuid.uuid4()).upper() for _ in range(2))
    certs = {"RootCertificate":root, "DeviceCertificate":device, "HostCertificate":client}
    record = {key:cert.public_bytes(serialization.Encoding.PEM) for key,cert in certs.items()}
    record.update(HostID=host, SystemBUID=system)
    options = {"HostName":"Skydive " + BUILD, "ProtocolVersion":"2", "PairRecord":record,
               "PairingOptions":{"ExtendedPairingErrors":True}}
    response = {"version":1, "nonce":token, "host":host, "system":system,
                "identity":b64(hashlib.sha256((host+identifier).encode("utf8")).digest()),
                "root":b64(root.public_bytes(serialization.Encoding.DER)),
                "device":b64(device.public_bytes(serialization.Encoding.DER)),
                "client":b64(client.public_bytes(serialization.Encoding.DER))}
    return options, json.dumps(response,separators=(",",":")).encode("ascii"), deadline

async def read_public(files):
    if not await files.exists(REQUEST):
        return None
    info = await files.stat(REQUEST)
    require(info["st_ifmt"] == "S_IFREG" and 1 <= int(info["st_size"]) <= 2048, "拒绝非标准请求文件")
    h = await files.fopen(REQUEST, "r")
    try:
        return await files.fread(h, 2049)
    finally:
        await files.fclose(h)

async def exchange(files, phone, ui, *, wait=600):
    ui("等待手机发起一次授权。请打开 Skydive 的连接助手，保持 Wi-Fi 和小火箭不变。")
    end = time.monotonic() + wait
    while time.monotonic() < end:
        raw = await read_public(files)
        if raw is not None:
            break
        await asyncio.sleep(1)
    else:
        raise Halt("等待已结束，未提交授权")
    options, response, deadline = create_request(
        raw, await phone.get_value("", "DevicePublicKey"), phone.udid, int(time.time()))
    require(await read_public(files) == raw, "授权已取消或发生变化")
    require(not await files.exists(DIRECTORY+"response.json"), "已有授权回复，未重复提交")
    # A new, separate USB pairing request. No new credentials are saved in Apple
    # Devices on Windows, and the original host's trust is never updated or deleted.
    conn = await ServiceConnection.create_using_usbmux(phone.udid, SERVICE_PORT, connection_type="USB")
    pair = options["PairRecord"]
    try:
        client = UsbmuxLockdownClient(conn, host_id=pair["HostID"], system_buid=pair["SystemBUID"],
                                      label="Skydive", identifier=phone.udid)
        ui("请在本机确认 Skydive 的系统信任提示。不会索取密码。")
        async def cancelled():
            while True:
                await asyncio.sleep(1)
                if await read_public(files) != raw or time.time() >= deadline:
                    return
        pair_task = asyncio.create_task(client._request_pair(options,timeout=115))
        watcher = asyncio.create_task(cancelled())
        try:
            done, _ = await asyncio.wait({pair_task,watcher},return_when=asyncio.FIRST_COMPLETED)
            require(watcher not in done, "请求已撤销或 USB 已断开")
            reply = await pair_task
            require(reply.get("Request") == "Pair" and "Error" not in reply, "设备没有同意本次授权")
            del reply
        finally:
            watcher.cancel()
            pair_task.cancel()
            await asyncio.gather(watcher,pair_task,return_exceptions=True)
    finally:
        await conn.close()
    require(await read_public(files) == raw and time.time() < deadline, "手机已结束本次准备")
    temp = DIRECTORY + "response.tmp"
    require(not await files.exists(temp), "已有临时回复，未覆盖")
    await files.set_file_contents(temp,response)
    require(await read_public(files) == raw, "请求已取消")
    await files.rename(temp,DIRECTORY + "response.json")
    ui("USB 授权已返回。请在 Skydive 自检页点一次「开始测试」，保持竖屏并松手。")

async def enroll(app_id, allowed, ui=print):
    logging.disable(logging.CRITICAL)
    usb = [d for d in await list_devices() if d.is_usb]
    require(len(usb)==1 and usb[0].serial.lower() in allowed, "请只连接签名允许的这部 iPhone")
    async with await create_using_usbmux(serial=usb[0].serial, connection_type="USB",autopair=False) as phone:
        require(phone.paired and phone.udid.lower() in allowed, "需要已信任的 USB 连接")
        require(await phone.get_developer_mode_status(), "设备开发者模式未打开")
        require(await phone.get_enable_wifi_connections(), "手机未启用 Wi-Fi 同步，本工具不会更改手机设置")
        async with InstallationProxyService(phone) as apps:
            match = (await apps.lookup({"BundleIDs":[app_id],"ReturnAttributes":["CFBundleVersion"]}) or {}).get(app_id)
            require(match and match.get("CFBundleVersion")==BUILD, "未找到对应版本的 Skydive " + BUILD)
        async with await HouseArrestService.create(phone,app_id) as files:
            await asyncio.wait_for(exchange(files,phone,ui), timeout=760)
