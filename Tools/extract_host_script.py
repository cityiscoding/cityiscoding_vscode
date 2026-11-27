import sys

src = open('Sources/Services/ExtensionHostScript.swift', encoding='utf-8').read()
marker = 'static let source = #"""'
i = src.index(marker)
start = src.index('\n', i) + 1
end = src.index('"""#', start)
body = src[start:end]
open('/tmp/host.js', 'w', encoding='utf-8').write(body)
print('extracted bytes:', len(body))
print('lines:', body.count('\n'))
