import os, socket, struct, subprocess, tempfile
from pathlib import Path
root = Path(__file__).resolve().parents[3]
swift = os.environ.get('SWIFTC', 'swiftc')
p = lambda *v: struct.pack('!' + 'H'*len(v), *v)
u = lambda v: struct.pack('!I', v & 0xffffffff)
with tempfile.TemporaryDirectory() as d:
    exe = d+'/client'
    subprocess.run([swift, str(root/'Sources/Services/RFBClient.swift'), str(Path(__file__).with_name('main.swift')), '-o', exe], check=True)
    def test(name, width, height, body, expected):
        path = d+'/sock'
        server = socket.socket(socket.AF_UNIX); server.bind(path); server.listen()
        proc = subprocess.Popen([exe, path], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        conn, _ = server.accept(); conn.settimeout(3)
        def send(data):
            for b in data: conn.sendall(bytes([b]))
        def recv(n):
            data = b''
            while len(data)<n:
                b = conn.recv(n-len(data))
                if not b: raise EOFError()
                data += b
            return data
        try:
            send(b'RFB 003.008\n'); recv(12); send(b'\x01\x01'); recv(1); send(u(0)); recv(1)
            send(p(width,height)+bytes(16)+u(1)+b'x')
            if body is not None:
                recv(20); recv(16); recv(10); send(body)
                if name in ("partial disconnect", "fragmented raw copy resize"): conn.shutdown(socket.SHUT_WR)
            output, err = proc.communicate(timeout=5)
            assert proc.returncode == 0, (name, output, err)
            assert all(x in output for x in expected), (name, output, err)
            print('PASS', name)
        finally:
            conn.close(); server.close(); os.unlink(path)
    raw = bytes([1,2,3,4,5,6,7,8])
    rect = lambda x,y,w,h,e: p(x,y,w,h)+u(e)
    test('fragmented raw copy resize', 2, 1, b'\0\0'+p(3)+rect(0,0,2,1,0)+raw+rect(1,0,1,1,1)+p(0,0)+rect(0,0,1,1,-223), ['FRAME 1 1 0,0,0,0', 'END'])
    test('out of bounds raw', 2, 1, b'\0\0'+p(1)+rect(1,0,2,1,0), ['END Hình chữ nhật'])
    test('oversize framebuffer', 4096, 4096, None, ['END Kích thước'])
    test('oversize resize', 2, 1, b'\0\0'+p(1)+rect(0,0,4096,4096,-223), ['END Kích thước'])
    test('partial disconnect', 2, 1, b'\0\0'+p(1)+rect(0,0,2,1,0)+b'\1', ['END Màn hình'])
    test('out of bounds copy', 2, 1, b'\0\0'+p(1)+rect(0,0,1,1,1)+p(2,0), ['END Hình chữ nhật'])
    test('oversize clipboard', 2, 1, b'\3\0\0\0'+u(1048577), ['END Dữ liệu clipboard'])
