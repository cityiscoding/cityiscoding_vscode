import re
import sys

src = open('Sources/Services/ExtensionEnvironmentUpdater.swift', encoding='utf-8').read()
i = src.index('static func installPatchSurfaceInGuest() async {')
start = src.index('let script = """', i) + len('let script = """')
end = src.index('"""', start)
body = src[start:end]
# Swift multi-line string strips the common leading indentation.
lines = body.split('\n')
indent = min((len(l) - len(l.lstrip()) for l in lines if l.strip()), default=0)
body = '\n'.join(l[indent:] if len(l) >= indent else l for l in lines)
open('/tmp/guest_patch.sh', 'w', encoding='utf-8').write(body)
print('extracted bytes:', len(body))
