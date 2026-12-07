#!/usr/bin/env python3
"""Local-only downloader checks. Run with python3 -I; override SWIFTC if needed."""
import http.server
import os
from pathlib import Path
import re
import subprocess
import tempfile
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]
SWIFTC = os.environ.get('SWIFTC', str(Path.home() / '.cache/3012-swift/swift-6.1.2-RELEASE-debian12/usr/bin/swiftc'))
SIZE = (2 << 20) + 319
PAYLOAD = bytes(range(251)) * (SIZE // 251) + bytes(range(SIZE % 251))

SWIFT = r'''
private final class Digest: StreamingDigest {
    var bytes = Data()
    func update(_ raw: UnsafeRawBufferPointer) { bytes.append(contentsOf: raw) }
    func hexDigest() -> String { String(bytes.count) }
}
private final class RecordingSink: ByteSink {
    var blocks: [Int64] = []
    var limit: Int
    var reserved = 0
    var released = 0
    init(limit: Int = .max) { self.limit = limit }
    func reserve(_ count: Int) -> Int { let n = min(count, limit - reserved); reserved += n; return n }
    func commit(_ count: Int) { blocks.append(Int64(count)) }
    func release(_ count: Int) { released += count; reserved -= count }
}
@main struct Regression {
    static func main() async throws {
        let args = CommandLine.arguments
        let file = URL(fileURLWithPath: args[2])
        if args[1] == "buffer" {
            let fd = open(file.path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
            precondition(fd >= 0)
            defer { close(fd) }
            let sink = RecordingSink()
            let fetcher = PieceFetcher(fd: fd)
            fetcher.useSink(sink)
            defer { fetcher.close() }
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            let task = session.dataTask(with: URL(string: "http://127.0.0.1/")!)
            let size = (1 << 20) + 73
            // Deliberately tiny callbacks, with a tail not aligned to a disk block.
            for _ in 0..<size { fetcher.urlSession(session, dataTask: task, didReceive: Data([0x5a])) }
            precondition(fetcher.lastWritten == 1 << 20)
            precondition(sink.blocks == [Int64](repeating: 256 << 10, count: 4))
            fetcher.urlSession(session, task: task, didCompleteWithError: nil)
            precondition(sink.blocks.last == 73 && sink.blocks.count == 5)
            let actual = try Data(contentsOf: file)
            precondition(actual == Data(repeating: 0x5a, count: size))
            // Cancellation discards the unwritten tail rather than publishing it.
            fetcher.useSink(sink)
            fetcher.urlSession(session, dataTask: task, didReceive: Data([1, 2, 3]))
            fetcher.urlSession(session, task: task, didCompleteWithError: URLError(.cancelled))
            precondition(fetcher.lastWritten == Int64(size) && sink.blocks.count == 5)
            // A callback larger than the buffer must split cleanly, then flush its tail.
            let large = PieceFetcher(fd: fd)
            let largeSink = RecordingSink()
            large.useSink(largeSink)
            defer { large.close() }
            large.urlSession(session, dataTask: task, didReceive: Data(repeating: 0x33, count: size))
            large.urlSession(session, task: task, didCompleteWithError: nil)
            let largeActual = try Data(contentsOf: file)
            precondition(largeActual == Data(repeating: 0x33, count: size))
            precondition(large.lastWritten == Int64(size))
            // A range cut short (another connection took its second half): writing stops exactly at the new end and
            // the request ends as a success.
            let trimmed = PieceFetcher(fd: fd)
            let trimSink = RecordingSink(limit: 300_000)
            trimmed.useSink(trimSink)
            defer { trimmed.close() }
            trimmed.urlSession(session, dataTask: task, didReceive: Data(repeating: 0x44, count: 600_000))
            trimmed.urlSession(session, dataTask: task, didReceive: Data(repeating: 0x45, count: 10_000))
            precondition(trimmed.lastWritten == 300_000 && trimSink.blocks.reduce(0, +) == 300_000)
            let trimmedActual = try Data(contentsOf: file)
            precondition(trimmedActual.prefix(300_000) == Data(repeating: 0x44, count: 300_000))
            precondition(trimmedActual[300_000] == 0x33)
            // Failed disk writes must neither publish bytes nor mark the tail written; the reservation is released.
            let broken = PieceFetcher(fd: -1)
            let brokenSink = RecordingSink()
            broken.useSink(brokenSink)
            defer { broken.close() }
            broken.urlSession(session, dataTask: task, didReceive: Data(repeating: 0, count: 256 << 10))
            broken.urlSession(session, task: task, didCompleteWithError: nil)
            precondition(broken.lastWritten == 0 && brokenSink.blocks.isEmpty && brokenSink.reserved == 0)
            print("buffer: 1,048,649 callbacks -> 5 published writes; tail/cancel/large/trim/I-O failure passed")
            return
        }
        let digest = Digest()
        let downloader = SegmentedDownloader(source: URL(string: args[1])!, partial: file,
            connections: 3, chunkSize: 1 << 20, minimumSplit: 128 << 10, makeDigest: { digest }, onProgress: { _ in })
        if args.count > 3 && args[3] == "cancel" {
            let task = Task { try await downloader.run() }
            task.cancel()
            do { _ = try await task.value; fatalError("cancelled download succeeded") }
            catch is CancellationError { }
            catch let error as URLError where error.code == .cancelled { }
            precondition(!FileManager.default.fileExists(atPath: file.path))
            return
        }
        let result = try await downloader.run()
        let expected = try Data(contentsOf: URL(fileURLWithPath: args[3]))
        let actual = try Data(contentsOf: file)
        precondition(actual == expected)
        precondition(digest.bytes == expected)
        precondition(result.bytes == Int64(expected.count))
        if args.count > 4 { precondition(result.resumedBytes == Int64(args[4])!) }
        precondition(result.seconds >= 0)
        print("download: bytes=\(result.bytes) segmented=\(result.segmented) resumed=\(result.resumedBytes)")
    }
}
'''


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *args):
        pass

    def do_GET(self):
        byte_range = self.headers.get('Range')
        with self.server.guard:
            self.server.requests.append((self.path, byte_range))
        if self.path == '/redirect':
            self.send_response(302)
            self.send_header('Location', '/range')
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        if self.path == '/fallback' and byte_range:
            self.send_response(200)
            self.send_header('Content-Length', str(SIZE))
            self.end_headers()
            self.wfile.flush()
            # No probe body until the real GET starts. A body-reading probe cannot proceed.
            self.server.fallback_started.wait(10)
            return
        if self.path == '/fallback':
            self.server.fallback_started.set()
        start, end = 0, SIZE - 1
        if byte_range and self.path != '/fallback':
            start, end = map(int, re.fullmatch(r'bytes=(\d+)-(\d+)', byte_range).groups())
            self.send_response(206)
            self.send_header('Content-Range', f'bytes {start}-{end}/{SIZE}')
        else:
            self.send_response(200)
        self.send_header('Content-Length', str(end - start + 1))
        self.send_header('ETag', '"fixture-v1"')
        self.end_headers()
        try:
            if self.path == '/slow' and start == 0:
                # One slow connection: 1 MiB at about 0.4 MiB/s; every other range at full speed.
                position = start
                while position <= end:
                    chunk = PAYLOAD[position:min(end + 1, position + 16384)]
                    self.wfile.write(chunk)
                    self.wfile.flush()
                    position += len(chunk)
                    time.sleep(0.04)
                return
            if self.path == '/retry' and start == 0 and end > 0:
                with self.server.guard:
                    fail = not self.server.failed
                    self.server.failed = True
                if fail:
                    self.wfile.write(PAYLOAD[:300001])
                    self.wfile.flush()
                    self.close_connection = True
                    return
            self.wfile.write(PAYLOAD[start:end + 1])
        except (BrokenPipeError, ConnectionResetError):
            pass  # Header-only probes intentionally cancel their responses.


class DownloaderTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory(prefix='mc1h-downloader-tests-')
        cls.root = Path(cls.tmp.name)
        cls.binary = cls.root / 'regression'
        source = cls.root / 'regression.swift'
        source.write_text((ROOT / 'Sources/Services/SegmentedDownloader.swift').read_text() + '\n' + SWIFT)
        subprocess.run([SWIFTC, '-swift-version', '5', '-parse-as-library', str(source), '-o', str(cls.binary)], check=True)
        cls.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        cls.server.guard = threading.Lock()
        cls.server.requests = []
        cls.server.failed = False
        cls.server.fallback_started = threading.Event()
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()
        cls.expected = cls.root / 'expected'
        cls.expected.write_bytes(PAYLOAD)

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.thread.join()
        cls.tmp.cleanup()

    def run_download(self, route, resumed=0):
        file = self.root / (route + '.part')
        subprocess.run([str(self.binary), f'http://127.0.0.1:{self.server.server_port}/{route}', str(file), str(self.expected), str(resumed)], check=True, timeout=15)

    def test_buffered_callbacks(self):
        subprocess.run([str(self.binary), 'buffer', str(self.root / 'buffer')], check=True, timeout=15)

    def test_header_only_fallback(self):
        self.run_download('fallback')
        self.assertTrue(self.server.fallback_started.is_set())

    def test_redirect_and_segmented_digest(self):
        self.run_download('redirect')

    def test_partial_piece_retry(self):
        self.run_download('retry')
        with self.server.guard:
            requests = [r[1] for r in self.server.requests if r[0] == '/retry' and r[1]]
        # The broken first answer wrote one 256 KiB block; the retry continues there instead of from byte 0.
        self.assertEqual(requests.count('bytes=0-1048575'), 1)
        self.assertTrue(any(r.startswith('bytes=262144-') for r in requests), requests)

    def test_idle_connection_takes_half_of_slow_range(self):
        started = time.monotonic()
        self.run_download('slow')
        elapsed = time.monotonic() - started
        with self.server.guard:
            starts = [int(r[1][6:].split('-')[0]) for r in self.server.requests if r[0] == '/slow' and r[1] and r[1] != 'bytes=0-0']
        # Some range starts inside a piece: an idle connection took over part of the slow one.
        self.assertTrue(any(s % (1 << 20) for s in starts), starts)
        # Alone, the slow connection needs ~2.6 s for its megabyte.
        self.assertLess(elapsed, 2.4)

    def test_resume(self):
        import json
        file = self.root / 'range.part'
        file.write_bytes(PAYLOAD[:1 << 20] + bytes(SIZE - (1 << 20)))
        Path(str(file) + '.state').write_text(json.dumps(dict(total=SIZE, chunk=1 << 20, validator='"fixture-v1"', done=[0])))
        with self.server.guard:
            first_request = len(self.server.requests)
        self.run_download('range', 1 << 20)
        self.assertFalse(Path(str(file) + '.state').exists())
        with self.server.guard:
            self.assertNotIn(('/range', 'bytes=0-1048575'), self.server.requests[first_request:])

    def test_pre_cancelled_probe(self):
        subprocess.run([str(self.binary), f'http://127.0.0.1:{self.server.server_port}/range', str(self.root / 'cancel.part'), 'cancel'], check=True, timeout=5)


if __name__ == '__main__':
    unittest.main()
