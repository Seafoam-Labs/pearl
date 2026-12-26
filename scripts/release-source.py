#!/usr/bin/env python3
"""Make a deterministic worktree source archive and checksum-locked Arch recipe.

libpearl is a packaged build dependency (makedepends, installed by Shelly), so
the archive carries only pearl; the recipe's prepare() links the installed
libpearl source tree (/usr/share/zig/libpearl, overridable with LIBPEARL_PREFIX)
as the sibling the path dependencies resolve against. The published revision
and tarball checksum of the libpearl package itself are recorded in
packaging/release.json and pinned by libpearl's own repository recipe.
"""
import argparse, gzip, hashlib, io, json, os, re, tarfile
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
EXCLUDE={'__pycache__', '.zig-cache', 'zig-pkg', 'zig-out', '.cache', '.git', 'artifacts', 'target', '.ruff_cache', '.venv', '.pytest_cache'}
def archive(root, output):
    meta=json.loads((root/'packaging/release.json').read_text())
    epoch=int(os.environ.get('SOURCE_DATE_EPOCH',meta['source_date_epoch']))
    version=meta['arch_pkgver']; output.mkdir(parents=True,exist_ok=True)
    entries=[]
    def collect(base, prefix, names):
        for name in names:
            path=base/name
            if path.is_file():entries.append((prefix,path,base))
            elif path.is_dir():
                entries.extend((prefix,p,base) for p in path.rglob('*') if p.is_file() and not EXCLUDE.intersection(p.relative_to(path).parts) and not p.name.endswith('.pyc'))
    collect(root, f'pearl-{version}', ('build.zig','build.zig.zon','.zigversion','README.md','LICENSE','src','spikes','plugins','bindings','resources','scripts','packaging','tests','docs','themes','community-repository','subprojects/phyto','subprojects/dome','subprojects/coral','subprojects/kelpie'))
    target=output/f'pearl-{version}.tar.gz'
    with target.open('wb') as raw, gzip.GzipFile(filename='',fileobj=raw,mode='wb',mtime=epoch) as compressed, tarfile.open(fileobj=compressed,mode='w|',format=tarfile.PAX_FORMAT) as tar:
        for prefix,p,base in sorted(entries,key=lambda e:f'{e[0]}/{e[1].relative_to(e[2])}'):
            if p.is_symlink():raise ValueError(f'Source symlink must be reviewed: {p}')
            data=p.read_bytes();info=tarfile.TarInfo(f'{prefix}/{p.relative_to(base)}')
            info.size=len(data);info.mode=0o755 if p.stat().st_mode&0o111 else 0o644
            info.uid=info.gid=0;info.uname=info.gname='';info.mtime=epoch
            tar.addfile(info,io.BytesIO(data))
    digest=hashlib.sha256(target.read_bytes()).hexdigest()
    recipe=(root/'packaging/arch/PKGBUILD').read_text()
    # The checked-in recipe targets a published tag. Local archives use the
    # worktree's version metadata and their own bytes, without a remote URL.
    for pattern,replacement in (
        (r'^pkgver=.*$',f'pkgver={version}'),
        (r'^source=\("[^"\n]+"','source=("pearl-$pkgver.tar.gz"'),
        (r"^sha256sums=\('[^'\n]+'",f"sha256sums=('{digest}'"),
    ):
        recipe,count=re.subn(pattern,lambda match: replacement,recipe,count=1,flags=re.MULTILINE)
        if count!=1:raise ValueError(f'Missing release recipe field: {pattern}')
    (output/'PKGBUILD').write_text(recipe)
    # Retire output left by the former standalone backend recipe.
    (output/'PKGBUILD.portal').unlink(missing_ok=True)
    result={'archive':target.name,'sha256':digest,'source_date_epoch':epoch,'version':meta['version'],'files':len(entries)}
    (output/'source.json').write_text(json.dumps(result,indent=2)+'\n');return result
if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--output',type=Path,required=True)
    a=p.parse_args();print(json.dumps(archive(ROOT,a.output.resolve()),indent=2))
