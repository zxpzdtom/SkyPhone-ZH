"""SkyPhone 中文版：生成只使用现有 VPN 的独立工程，保留原版工程入口。"""
from pathlib import Path
import subprocess, re
root=Path(__file__).resolve().parents[1]
s=(root/'project.yml').read_text().replace('name: CellUseDemo','name: SkyPhoneZH',1)
s=re.sub('  GlideTunnel:\\n.*?  SkydiveActivity:', '  SkydiveActivity:',s,flags=re.S)
s=s.replace('      - target: GlideTunnel\n        embed: true\n','')
s=s.replace('        CODE_SIGN_ENTITLEMENTS: Config/SkyPhone.entitlements','        SWIFT_ACTIVE_COMPILATION_CONDITIONS: "$(inherited) SKY_EXTERNAL"')
assert 'GlideTunnel' not in s and 'SKY_EXTERNAL' in s
spec=root/'project.external.yml'
spec.write_text(s)
try:
    subprocess.run(['xcodegen','generate','--spec',spec.name],cwd=root,check=True)
finally:
    spec.unlink(missing_ok=True)
