# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
"""Offline device selection tests. No USB commands are executed."""
import sys, os, tempfile, json, zipfile, hashlib, plistlib
from unittest.mock import patch
from pathlib import Path
from types import SimpleNamespace
base=Path(__file__).resolve().parent
sys.path.insert(0,str(base))
with tempfile.TemporaryDirectory() as tmp:
 os.environ["LOCALAPPDATA"]=str(tmp)
 import install_usb
 root=install_usb.BASE
 root.mkdir()
 name="Skydive-123-Development-20261224-010101.ipa"
 ipa=root/name
 test='00000000-0000000000000001'
 with zipfile.ZipFile(ipa,'w') as z:
  for item in range(3):
   z.writestr(f"unit{item}/embedded.mobileprovision",b'TEST-'+plistlib.dumps({'ProvisionedDevices':[test]}))
 (root/'signed-123.txt').write_text(name+'\n'+hashlib.sha256(ipa.read_bytes()).hexdigest()+'\n')
 def exercise(devices,consent,should_install):
  launches=[]
  def fake(args,**kw):
   if '--simple' in args:
    assert '--usb' in args and 'list' in args
    return SimpleNamespace(returncode=0,stdout=json.dumps(devices))
   assert args[-6:]==['apps','install','--developer','--udid',test,str(ipa)]
   launches.append('install')
   return SimpleNamespace(returncode=0)
  with patch("builtins.input",return_value=consent),patch("builtins.print"):
   try:install_usb.install(run=fake)
   except SystemExit:assert not should_install
  assert len(launches)==int(should_install)
 exercise([], 'YES',False)
 exercise([test,test],'YES',False)
 exercise(['00000000-0000000000000002'],'YES',False)
 exercise([test],'NO',False)
 exercise([test],'YES',True)
 ipa.write_bytes(b'invalid')
 exercise([test],'YES',False)
 print('PASS offline guard fixtures: missing/extra devices, wrong ID, changed archive, declined confirmation. Only one allowed device + consent reached the stub.')
