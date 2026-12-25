"""Throwaway: can two saves leave a store's files looking the same? One line per disk format."""
import os, sqlite3, subprocess, sys, tempfile

def revision(path):
    def part(p):
        try: s = os.stat(p)
        except FileNotFoundError: return None
        return None if s.st_size == 0 else (s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns, s.st_ctime_ns)
    return part(path), part(path + "-wal")

def fine(rev): return all(p is None or p[3] % 1_000_000_000 % 1_000_000 for p in rev)

def measure(label, folder, saves=4000):
    path = os.path.join(folder, "probe.store")
    db = sqlite3.connect(path, isolation_level=None)
    db.execute("PRAGMA journal_mode=WAL"); db.execute("PRAGMA synchronous=NORMAL"); db.execute("PRAGMA wal_autocheckpoint=8")
    db.execute("CREATE TABLE t(v TEXT)"); db.execute("INSERT INTO t VALUES('00000000')")
    last = revision(path); same = unsafe = refused = first = 0
    for i in range(saves):
        db.execute("UPDATE t SET v=?", (f"{i + 1:08d}",))
        now = revision(path)
        if now == last:
            same += 1; first = first or i + 1
            unsafe += fine(now)
        refused += not fine(now)
        last = now
    db.close()
    print(f"FILETIMES {label}: saves={saves} looked-unchanged={same} looked-unchanged-and-reusable={unsafe} not-reusable={refused}", flush=True)

with tempfile.TemporaryDirectory() as d: measure("APFS (runner disk)", d)
for kind in ("HFS+", "ExFAT", "MS-DOS FAT32"):
    with tempfile.TemporaryDirectory() as d:
        image, mount = os.path.join(d, "disk.dmg"), os.path.join(d, "mount"); os.mkdir(mount)
        subprocess.run(["hdiutil", "create", "-quiet", "-size", "100m", "-fs", kind, "-volname", "PROBE", image], check=True)
        subprocess.run(["hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", mount, image], check=True)
        try: measure(kind, mount)
        except Exception as error: print("FILETIMES", kind, "could not run:", error)
        finally: subprocess.run(["hdiutil", "detach", "-quiet", "-force", mount])
