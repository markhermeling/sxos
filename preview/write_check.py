"""Run Fat32.Writing (preview/obj/write_check) through a sequence of writes on
fresh FAT32 images and check each image with fsck.fat and, independently,
with pyfatfs: every name and every byte as written.

    uv run --with pyfatfs python preview/write_check.py   (from sxos/)
"""
import os
import random
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
TOOL = HERE / "obj" / "write_check"
MKFS = shutil.which("mkfs.fat") or "/sbin/mkfs.fat"
FSCK = shutil.which("fsck.fat") or "/sbin/fsck.fat"


def run(img, *args, ok=True):
    r = subprocess.run([str(TOOL), str(img), *map(str, args)], capture_output=True, text=True)
    if (r.returncode == 0) != ok:
        sys.exit(f"write_check {' '.join(map(str, args))}: {r.stdout}{r.stderr}")


def fsck(img, label):
    r = subprocess.run([FSCK, "-n", str(img)], capture_output=True, text=True)
    if r.returncode != 0 or "differ" in r.stdout or "Free cluster summary" in r.stdout:
        sys.exit(f"fsck after {label}:\n{r.stdout}{r.stderr}")


def tree(img):
    """{path: bytes} for every file, read by pyfatfs."""
    from pyfatfs.PyFatFS import PyFatFS
    fs = PyFatFS(str(img), read_only=True)
    out = {}
    for path in fs.walk.files("/"):
        with fs.openbin(path) as f:
            out[path] = f.read()
    fs.close()
    return out


def check(sectors_per_cluster):
    tmp = Path(tempfile.mkdtemp())
    img = tmp / "card.img"
    subprocess.run([MKFS, "-F", "32", "-s", str(sectors_per_cluster), "-C", str(img), "65536"],
                   check=True, capture_output=True)
    rnd = random.Random(sectors_per_cluster)
    want = {}

    def put(dir_, name, size, chunk):
        host = tmp / "src.bin"
        data = rnd.randbytes(size)
        host.write_bytes(data)
        run(img, "put", dir_, name, host, chunk)
        want[f"/{dir_}/{name}" if dir_ else f"/{name}"] = data
        fsck(img, f"put {name}")

    run(img, "mkdir", "", "Books")
    run(img, "mkdir", "Books", "Blogs")
    run(img, "mkdir", "Books", "Papers")
    fsck(img, "mkdir")
    cluster = 512 * sectors_per_cluster
    sizes = [0, 1, 511, 512, 513, cluster - 1, cluster, cluster + 1, 3 * cluster + 7, 300_000]
    for i, size in enumerate(sizes):
        put("Books/Blogs", f"{i:02} A book of {size} bytes.epub", size, rnd.choice([1000, 512, 7, 65536]))
    put("Books/Papers", "Café – naïve ✓ 😀.epub", 5000, 999)
    put("Books/Papers", "L" * 200 + ".epub", 1234, 4096)
    put("Books", "short.txt", 10, 10)
    # Enough entries to grow the directory past its first cluster.
    for i in range(40):
        put("Books/Papers", f"Filler number {i} with a long name.epub", 100 + i, 64)

    run(img, "put", "Books/Blogs", "00 A book of 0 bytes.epub", tmp / "src.bin", ok=False)  # exists
    run(img, "mkdir", "Books", "bad:name", ok=False)

    run(img, "rename", "Books/Blogs", "05 A book of %d bytes.epub" % sizes[5], "renamed.epub.part")
    run(img, "rename", "Books/Blogs", "renamed.epub.part", "Renamed back.epub")
    want["/Books/Blogs/Renamed back.epub"] = want.pop("/Books/Blogs/05 A book of %d bytes.epub" % sizes[5])
    fsck(img, "rename")
    for i in (0, 3, 9):
        name = f"{i:02} A book of {sizes[i]} bytes.epub"
        run(img, "delete", "Books/Blogs", name)
        del want[f"/Books/Blogs/{name}"]
    for i in range(0, 40, 3):
        name = f"Filler number {i} with a long name.epub"
        run(img, "delete", "Books/Papers", name)
        del want[f"/Books/Papers/{name}"]
    fsck(img, "delete")
    # Reuse of freed slots and clusters.
    put("Books/Blogs", "After the deletes.epub", 2 * cluster + 3, 333)

    got = tree(img)
    if got.keys() != want.keys():
        sys.exit(f"names differ:\n only written: {sorted(want.keys() - got.keys())}\n"
                 f" only on the image: {sorted(got.keys() - want.keys())}")
    bad = [p for p in want if got[p] != want[p]]
    if bad:
        sys.exit(f"contents differ: {bad}")
    shutil.rmtree(tmp)
    print(f"ok: {sectors_per_cluster} sectors per cluster, {len(want)} files")


if __name__ == "__main__":
    os.chdir(HERE.parent)
    for spc in (1, 8, 64):
        check(spc)
