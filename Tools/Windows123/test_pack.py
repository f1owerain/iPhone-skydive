# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
# Offline development packaging test. The temporary files are never installed or distributed.
from pathlib import Path
import sys,subprocess,tempfile,zipfile,hashlib,plistlib,datetime as dt
root=Path(__file__).resolve().parent
sys.path.insert(0,str(root))
import skydive_sign as s
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization as ser
from cryptography.x509.oid import NameOID,ExtendedKeyUsageOID
from unittest.mock import patch
from copy import deepcopy
rc=root/'runtime/rcodesign.exe'
ipa=Path(sys.argv[1])
if hashlib.sha256(ipa.read_bytes()).hexdigest()!=s.HASH:raise ValueError("Only the verified release archive is supported")
s.BUILD=ipa.name.split('-')[3]
password=b"test-password-here"
encrypted,req=s.key_material('test@example.org',password)
assert b'ENCRYPTED' in encrypted and x509.load_pem_x509_csr(req).is_signature_valid
key=ser.load_pem_private_key(encrypted,password)
print('PASS local encrypted key, CSR signature and public key match')
now=dt.datetime.now(dt.timezone.utc)
team="TEST000000"
subject=x509.Name([x509.NameAttribute(NameOID.ORGANIZATIONAL_UNIT_NAME,team),x509.NameAttribute(NameOID.COMMON_NAME,"Offline fixture")])
cert=x509.CertificateBuilder().subject_name(subject).issuer_name(subject).public_key(key.public_key()).serial_number(2).not_valid_before(now-dt.timedelta(hours=1)).not_valid_after(now+dt.timedelta(days=2)).add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.CODE_SIGNING]),critical=False).sign(key,hashes.SHA256())
data={}
for name, (_,suffix) in s.PARTS.items():
 data[name]=dict(CreationDate=now-dt.timedelta(hours=2),ExpirationDate=now+dt.timedelta(days=1),Platform=['iOS'],TeamIdentifier=[team],DeveloperCertificates=[cert.public_bytes(ser.Encoding.DER)],ProvisionedDevices=['local-fixture-id'],ApplicationIdentifierPrefix=[team],Entitlements={'application-identifier':team+'.org.example.offline'+suffix,'keychain-access-groups':[team+'.*'],'com.apple.developer.team-identifier':team,'get-task-allow':True})
 if name!='activity':data[name]['Entitlements'][s.EXT]=[s.PACKET]
def invalid(test):
 try:s.validate(test,cert,now)
 except s.CheckError:return
 raise ValueError('unexpected profile accepted')
invalid(data)
# Use a mock subject only for exercising the metadata checks. Never generate a developer identity.
class Stub:
 def __getattr__(self,k):return getattr(cert,k)
 subject=x509.Name([x509.NameAttribute(NameOID.ORGANIZATIONAL_UNIT_NAME,team),x509.NameAttribute(NameOID.COMMON_NAME,"Apple Development: Mock only")])
mock=Stub()
def rejects(name,field,value,ent=False):
 p=deepcopy(data)
 q=p[name]['Entitlements'] if ent else p[name]
 q[field]=value
 try:s.validate(p,mock,now)
 except s.CheckError:return
 raise ValueError('unexpected profile accepted')
rejects('app',s.EXT,[],True)
rejects('tunnel',s.EXT,[],True)
rejects('app','ExpirationDate',now-dt.timedelta(days=1))
rejects('app','TeamIdentifier',['OTHER'])
rejects('app','DeveloperCertificates',[])
rejects('activity','application-identifier',team+'.org.example.wrong',True)
rejects('activity','ProvisionedDevices',['other'])
bundle,ent,_=s.validate(data,mock,now)
print('PASS wrong certificate, missing host/tunnel permission, expired profile, wrong team, wrong bundle, disjoint device list refused')
raw={k:b"0TEST"+plistlib.dumps(v) for k,v in data.items()}
for k,p in raw.items():assert s.decode_profile(p)['TeamIdentifier']==[team]
with tempfile.TemporaryDirectory() as t:
 tmp=Path(t)
 args=s.prepare(ipa,tmp,bundle,ent,raw)
 pair=s.credentials(tmp,key,cert)
 s.sign_command(rc,tmp,args,pair)
 s.verify_and_pack(tmp,tmp/'test.ipa',ent,raw,cert)
 with zipfile.ZipFile(tmp/'test.ipa') as z:
  assert not any(n.endswith(('.pem','.txt.pw','.p12','password.txt','.key')) for n in z.namelist())
  assert plistlib.loads(z.read(s.ROOT+'/Info.plist'))['BGTaskSchedulerPermittedIdentifiers']==[bundle+'.probe.*']
  assert all((z.getinfo(s.ROOT+'/'+n).external_attr>>16 & 0o111)==0o111 for n in ('CellUseDemo','PlugIns/GlideTunnel.appex/GlideTunnel','PlugIns/SkydiveActivity.appex/SkydiveActivity','Frameworks/WebRTC.framework/WebRTC'))
 print('PASS Windows rcodesign 0.29.0 test-key packaging of build',s.BUILD,'including Apple bundle IDs, BGTask identifiers, Mach-O XML+DER slots, CMS signer, WebRTC, both extensions and executable bits')
print('No Apple certificate, profile trust, installation, hardware or iOS entitlement acceptance tested. Mock files discarded.')
