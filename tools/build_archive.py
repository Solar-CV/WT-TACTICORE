"""通用 vromfs 成员替换器（2.61 客户端可用）。

原理：用客户端自带的 vromfs 库（work/vromfs-tool + work/python-libs）把归档
完整解包到临时目录，替换指定成员，再用 VromfsFile.pack_into 重新打包，最后
把原归档末尾 256 字节的 trailer 原样拼回去。

用法（必须用游戏自带的 python，因为它带 cp314 的 zstandard 扩展）：

  "D:\\...\\WarThunderOffline\\runtime\\python\\python.exe" build_archive.py ^
      --root "D:\\...\\WarThunderOffline" ^
      --archive client/game.vromfs.bin ^
      --out out/game.vromfs.bin ^
      --member game/es/unit_spawn_and_route.das=payload/unit_spawn_and_route.das ^
      --member game/es/offline_navigation.das=payload/offline_navigation.das

  --base 可指定用于打包的源归档（默认取 --root 下的线上归档）
  --keep  保留临时解包目录，便于排查

打包后会逐个回读成员并比对字节，不一致直接报错。
"""
import argparse
import hashlib
import io
import shutil
import sys
import tempfile
from pathlib import Path

VERSION = (2, 61, 0, 11)


def load_libs(root):
    for relative in ('work/python-libs', 'work/vromfs-tool/src', 'work/blk-tool/src'):
        sys.path.insert(0, str(root / relative))
    import construct as ct
    stream_read, stream_write = ct.stream_read, ct.stream_write
    stream_seek, stream_tell = ct.stream_seek, ct.stream_tell
    ct.stream_read = lambda stream, length, path="(vromfs)": stream_read(stream, length, path)
    ct.stream_write = lambda stream, data, length=None, path="(vromfs)": stream_write(
        stream, data, len(data) if length is None else length, path)
    ct.stream_seek = lambda stream, offset, whence=0, path="(vromfs)": stream_seek(stream, offset, whence, path)
    ct.stream_tell = lambda stream, path="(vromfs)": stream_tell(stream, path)
    from vromfs.bin import BinFile, PlatformType
    from vromfs.vromfs import VromfsFile
    return BinFile, PlatformType, VromfsFile


def sha256(path):
    digest = hashlib.sha256()
    with open(path, 'rb') as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b''):
            digest.update(chunk)
    return digest.hexdigest()


def read_member(BinFile, VromfsFile, archive_path, member):
    with tempfile.TemporaryDirectory() as tmp:
        with BinFile(archive_path) as packed, VromfsFile(packed) as archive:
            result = archive.unpack(Path(member), path=Path(tmp))
            if result.error:
                raise SystemExit(f'unpack failed: {member}: {result.error!r}')
        return (Path(tmp) / member).read_bytes()


def main():
    parser = argparse.ArgumentParser(description='vromfs member replacer')
    parser.add_argument('--root', required=True, help='游戏根目录')
    parser.add_argument('--archive', required=True, help='base archive, e.g. client/game.vromfs.bin')
    parser.add_argument('--out', required=True, help='output archive path')
    parser.add_argument('--member', action='append', default=[],
                        help='member=payload_path, repeatable')
    parser.add_argument('--base', help='override base archive path')
    parser.add_argument('--keep', action='store_true')
    args = parser.parse_args()

    root = Path(args.root)
    BinFile, PlatformType, VromfsFile = load_libs(root)

    base = Path(args.base) if args.base else root / args.archive
    out = Path(args.out)
    pairs = []
    for item in args.member:
        member, _, payload = item.partition('=')
        if not member or not payload:
            raise SystemExit(f'bad --member {item!r}, expected member=path')
        source = Path(payload)
        if not source.is_file():
            raise SystemExit(f'missing payload {source}')
        pairs.append((member, source))
    if not pairs:
        raise SystemExit('no --member given')

    out.parent.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix='vromfs-build-'))
    tree = work / 'tree'
    tree.mkdir()
    try:
        with BinFile(base) as packed, VromfsFile(packed) as archive:
            failures = [(str(r.path), repr(r.error)) for r in archive.unpack_iter(path=tree) if r.error]
        if failures:
            raise SystemExit(f'unpack failed: {failures[:3]}')

        for member, source in pairs:
            target = tree / member
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source, target)

        image = io.BytesIO()
        VromfsFile.pack_into(tree, image)
        size = image.tell()
        image.seek(0)
        with out.open('wb') as packed:
            BinFile.pack_into(image, packed, PlatformType.PC, VERSION, True, True, size)
        with base.open('rb') as original:
            original.seek(-256, 2)
            trailer = original.read()
        with out.open('ab') as stream:
            stream.write(trailer)

        for member, source in pairs:
            if read_member(BinFile, VromfsFile, out, member) != source.read_bytes():
                raise SystemExit(f'verify failed: {member}')
        print(f'{out}  {out.stat().st_size} bytes  sha256 {sha256(out)}')
    finally:
        if args.keep:
            print(f'tree kept at {tree}')
        else:
            shutil.rmtree(work, ignore_errors=True)


if __name__ == '__main__':
    main()
