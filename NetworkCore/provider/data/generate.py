# Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
"""Regenerate the offline mainland network snapshot from two attributed files."""
from pathlib import Path
import hashlib, ipaddress as ip, sys
dst = Path(__file__).parent
def checked(name, digest):
    data=Path(name).read_bytes()
    assert hashlib.sha256(data).hexdigest()==digest
    return data.decode().splitlines()
lines=checked(sys.argv[1],"3ff7c78a47afe324643359254318220656b1f466ea7bb984ae93a8c8387caa53")
dns=checked(sys.argv[2],"2dff4aa4bd6a9d90de4d95bb2e741f1192917bc0222c119d60b0b9d7b27fdc74")
ranges={4:[],6:[]}
for line in lines:
    a=line.split("|")
    if len(a)<7 or a[1]!='CN' or a[6] not in ('allocated','assigned'):continue
    if a[2]=='ipv4':
        start=ip.IPv4Address(a[3])
        ranges[4].extend(ip.summarize_address_range(start,start+int(a[4])-1))
    if a[2]=='ipv6':
        ranges[6].append(ip.IPv6Network(a[3]+'/'+a[4]))
prefixes=[str(p) for family in (4,6) for p in ip.collapse_addresses(ranges[family])]
domains=sorted({l.split('/')[1].lower() for l in dns if l.startswith('server=/')})
(dst/'prefixes.txt').write_text('\n'.join(prefixes)+'\n')
(dst/'domains.txt').write_text('\n'.join(domains)+'\n')
print(len(prefixes),'prefixes',len(domains),'domain suffixes')
