"""Run on a local Windows Python with the USB dependencies. All data is synthetic."""
import base64
import json
import plistlib
from pathlib import Path
import sys
import time
import unittest
import uuid
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch
from cryptography import x509
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes, serialization as ser
from cryptography.hazmat.primitives.asymmetric import padding, rsa
sys.path.insert(0,str(Path(__file__).resolve().parent))
import enroll as e

key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
devicekey = rsa.generate_private_key(public_exponent=65537, key_size=2048)
device = devicekey.public_key().public_bytes(ser.Encoding.PEM,ser.PublicFormat.PKCS1)
identity = 'SYNTHETIC-PHONE'

def make(now=None):
    deadline = int(now or time.time()) + 240
    nonce = str(uuid.uuid4()).upper()
    proof = key.sign(f"Skydive-USB-v1|{nonce}|{deadline}".encode(),padding.PKCS1v15(),hashes.SHA256())
    return json.dumps(dict(version=1,nonce=nonce,deadline=deadline,proof=e.b64(proof),
        publicKey=e.b64(key.public_key().public_bytes(ser.Encoding.DER,ser.PublicFormat.PKCS1)))).encode()

class Phone:
    udid=identity
    async def get_value(self,domain,name):
        assert domain == "" and name == "DevicePublicKey"
        return device

class Files:
    def __init__(self):
        self.docs = {e.REQUEST:make()}
    async def exists(self,path): return path in self.docs
    async def stat(self,path): return dict(st_ifmt="S_IFREG",st_size=len(self.docs[path]))
    async def fopen(self,path,mode):
        assert mode=="r" and path==e.REQUEST
        return path
    async def fread(self,h,n):return self.docs[h][:n]
    async def fclose(self,h):pass
    async def set_file_contents(self,path,raw):
        assert path == e.DIRECTORY+"response.tmp"
        self.docs[path] = raw
    async def rename(self,src,target):
        assert target==e.DIRECTORY+"response.json"
        self.docs[target] = self.docs.pop(src)

class Check(unittest.IsolatedAsyncioTestCase):
    async def test_target_guards_without_a_device(self):
        build=plistlib.loads((Path(__file__).resolve().parents[2]/"Config/Info.plist").read_bytes())["CFBundleVersion"]
        self.assertEqual(e.BUILD,build)
        app="org.example.local"
        dev=SimpleNamespace(is_usb=True, serial=identity)
        fake=SimpleNamespace(paired=True, udid=identity, get_developer_mode_status=AsyncMock(return_value=True),
                             get_enable_wifi_connections=AsyncMock(return_value=True))
        for devices,allowed,installed,accepted in [
            ([],True,build,False), ([dev,dev],True,build,False), ([dev],False,build,False),
            ([dev],True,"0",False), ([dev],True,build,True)
        ]:
            held=AsyncMock()
            held.__aenter__.return_value=fake
            apps=AsyncMock()
            apps.__aenter__.return_value.lookup.return_value={app:{"CFBundleVersion":installed}}
            with patch.object(e,"list_devices",AsyncMock(return_value=devices)), \
                 patch.object(e,"create_using_usbmux",AsyncMock(return_value=held)) as opened, \
                 patch.object(e,"InstallationProxyService",return_value=apps), \
                 patch.object(e.HouseArrestService,"create",AsyncMock(return_value=AsyncMock())) as storage, \
                 patch.object(e,"exchange",AsyncMock()) as exchange:
                if accepted:
                    await e.enroll(app,{identity.lower()})
                    opened.assert_awaited_once_with(serial=identity,connection_type="USB",autopair=False)
                    storage.assert_awaited_once_with(fake,app)
                    exchange.assert_awaited_once()
                else:
                    with self.assertRaises(e.Halt):
                        await e.enroll(app,{identity.lower()} if allowed else set())
                    storage.assert_not_awaited()
                    exchange.assert_not_awaited()
                    if not allowed or len(devices)!=1:
                        opened.assert_not_awaited()

    def test_proof_and_certs(self):
        now=int(time.time())
        raw=make(now)
        req, reply, end=e.create_request(raw,device,identity,now)
        self.assertEqual(req["HostName"], "Skydive " + e.BUILD)
        certs=json.loads(reply)
        self.assertEqual(end,now+240)
        self.assertEqual(set(req["PairRecord"]),{"HostID","SystemBUID","RootCertificate","DeviceCertificate","HostCertificate"})
        self.assertEqual(set(certs),{"nonce","version","host","system","identity","root","device","client"})
        self.assertNotIn(identity.encode(),reply)
        self.assertNotIn('PRIVATE',str(req))
        self.assertNotIn("EscrowBag",str(req))
        root,host,dev = (x509.load_der_x509_certificate(base64.b64decode(certs[k])) for k in ("root","client","device"))
        for cert in (host,dev): cert.verify_directly_issued_by(root)
        self.assertEqual(host.public_key(),key.public_key())
        self.assertEqual(dev.public_key(),devicekey.public_key())
        self.assertNotEqual(certs["system"],certs["host"])
    def test_reject_stale_changed_or_oversize(self):
        now=int(time.time())
        raw=make(now)
        for t in [now+240,now-21]:
            with self.assertRaises(e.Halt): e.parse(raw,t)
        with self.assertRaises(e.Halt): e.parse(b"x"*2049,now)
        doc=json.loads(raw); doc["deadline"]-=1
        with self.assertRaises(InvalidSignature):e.parse(json.dumps(doc).encode(),now)
        doc["extra"]=True
        with self.assertRaises(e.Halt):e.parse(json.dumps(doc).encode(),now)
    async def test_one_shot(self):
        for mode in ("allow","reject","cancel","already"):
            files=Files()
            out=e.DIRECTORY+"response.json"
            if mode=="already":files.docs[out]=b"previous"
            calls=[]
            class Conn:
                async def close(self):calls.append("closed")
            async def connect(udid,port,connection_type):
                self.assertEqual((udid,port,connection_type),(identity,e.SERVICE_PORT,"USB"))
                return Conn()
            class Client:
                def __init__(self,conn,**kw): pass
                async def _request_pair(self,record,timeout):
                    calls.append("pair")
                    if mode=="cancel": files.docs.pop(e.REQUEST)
                    if mode=="reject":return {"Request":"Pair","Error":"UserDeniedPairing"}
                    return {"Request":"Pair","EscrowBag":b"NEVER_EXPORT"}
            with patch.object(e.ServiceConnection,"create_using_usbmux",connect),patch.object(e,"UsbmuxLockdownClient",Client):
                if mode=="allow":
                    await e.exchange(files,Phone(),lambda s:None)
                    self.assertNotIn(b"NEVER_EXPORT",files.docs[out])
                    self.assertEqual(json.loads(files.docs[out])['nonce'],json.loads(files.docs[e.REQUEST])['nonce'])
                else:
                    with self.assertRaises(e.Halt):await e.exchange(files,Phone(),lambda s:None)
                    self.assertEqual(files.docs.get(out),b"previous" if mode=="already" else None)
            self.assertEqual(calls,[] if mode=="already" else ["pair","closed"])
if __name__=="__main__":
    unittest.main()
