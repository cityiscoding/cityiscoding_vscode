#!/usr/bin/env python3
"""Copy an Alpine minirootfs tarball and add the 3012 overlay (profile, apt/sudo shims, repositories)."""
import io
import os
import sys
import tarfile


def main(src, dst, overlay_dir, branch):
    with tarfile.open(src, "r:gz") as tin:
        members = tin.getmembers()
        prefix = "./" if members and members[0].name.startswith("./") else ""

        def name(path):
            return prefix + path.strip("/")

        files = {}  # archive path -> (bytes|None, mode, type, linkname)
        for root, dirs, fnames in os.walk(overlay_dir):
            for f in fnames:
                full = os.path.join(root, f)
                rel = os.path.relpath(full, overlay_dir)
                if os.path.islink(full):
                    files[name(rel)] = (None, 0o777, tarfile.SYMTYPE, os.readlink(full))
                else:
                    with open(full, "rb") as fh:
                        files[name(rel)] = (fh.read(), os.stat(full).st_mode & 0o777, tarfile.REGTYPE, "")
        repos = "https://dl-cdn.alpinelinux.org/alpine/%s/main\nhttps://dl-cdn.alpinelinux.org/alpine/%s/community\n" % (branch, branch)
        files[name("etc/apk/repositories")] = (repos.encode(), 0o644, tarfile.REGTYPE, "")
        files[name("etc/resolv.conf")] = (b"nameserver 1.1.1.1\nnameserver 8.8.8.8\n", 0o644, tarfile.REGTYPE, "")
        files[name("etc/3012-alpine-branch")] = (branch.encode() + b"\n", 0o644, tarfile.REGTYPE, "")
        replaced = {n.rstrip("/") for n in files}

        with tarfile.open(dst, "w:gz", format=tarfile.GNU_FORMAT) as tout:
            existing_dirs = set()
            for m in members:
                key = m.name.rstrip("/")
                if m.isdir():
                    existing_dirs.add(key)
                if key in replaced:
                    continue
                tout.addfile(m, tin.extractfile(m) if m.isreg() else None)
            for d in ("workspace", "documents", "usr/local/bin", "etc/profile.d", "etc/apk"):
                if name(d) not in existing_dirs:
                    ti = tarfile.TarInfo(name(d))
                    ti.type, ti.mode, ti.uid, ti.gid = tarfile.DIRTYPE, 0o755, 0, 0
                    tout.addfile(ti)
            for path, (data, mode, typ, link) in sorted(files.items()):
                ti = tarfile.TarInfo(path)
                ti.mode, ti.uid, ti.gid, ti.type = mode, 0, 0, typ
                if typ == tarfile.SYMTYPE:
                    ti.linkname = link
                    tout.addfile(ti)
                else:
                    ti.size = len(data)
                    tout.addfile(ti, io.BytesIO(data))


if __name__ == "__main__":
    if len(sys.argv) != 5:
        sys.exit("usage: make_rootfs.py <src.tar.gz> <dst.tar.gz> <overlay-dir> <alpine-branch>")
    main(*sys.argv[1:])
