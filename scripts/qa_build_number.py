#!/usr/bin/env python3
"""Reserve one project-wide build number before Xcode builds. Never edits the project.

Debug builds use local checkout state. Stocked Release builds use one persistent
ledger on the designated distribution Mac, shared by its Xcode checkouts.
A process lock and atomic replacement prevent duplicate reservations.
"""
import argparse
import fcntl
import os
from pathlib import Path
import plistlib
import re
import tempfile

RELEASE_LEDGER = Path.home() / "Library/Application Support/Sowens Studios/Stocked/ReleaseBuilds"

BUILD = re.compile(r"(CURRENT_PROJECT_VERSION\s*=\s*)([0-9]+(?:\.[0-9]+)*)(\s*;)")
def next_number(text, floor=0):
    values = BUILD.findall(text)
    if not values:
        raise ValueError("No numeric CURRENT_PROJECT_VERSION settings found")
    # Transition a legacy dotted build to an integer strictly above its major.
    number = max([floor] + [int(value.split('.')[0]) for _, value, _ in values]) + 1
    return number


def atomic_write(path, text):
    mode = path.stat().st_mode & 0o777 if path.exists() else 0o644
    fd, name = tempfile.mkstemp(prefix=path.name + '.', dir=path.parent)
    try:
        with os.fdopen(fd, 'w') as handle:
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(name, mode)
        os.replace(name, path)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def reserve(project, floor=0, reservation_dir=None, release_state=None):
    project = Path(project).resolve()
    path = project / 'project.pbxproj'
    state = Path(release_state) if release_state is not None else project.parent / '.qa-build'
    if release_state is not None:
        if not (state / 'number').is_file():
            raise ValueError("No Stocked release ledger. Archive on the designated release Mac.")
        if state.is_symlink() or state.stat().st_uid != os.getuid() or state.stat().st_mode & 0o077:
            raise ValueError("The Stocked release ledger must be a private local directory.")
        if (state / 'number').is_symlink():
            raise ValueError("The Stocked release counter must be a regular local file.")
    else:
        state.mkdir(exist_ok=True)
    with (state / 'lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        counter = state / 'number'
        stored = int(counter.read_text().strip()) if release_state is not None or counter.exists() else 0
        if release_state is not None and stored < 450:
            raise ValueError("Release ledger is below the known Stocked build history.")
        local_counter = project.parent / '.qa-build/number'
        if release_state is not None and local_counter.is_file():
            floor = max(floor, int(local_counter.read_text().strip()))
        number = next_number(path.read_text(), max(floor, stored))
        # Commit the reservation first. An interrupted write can skip, never reuse.
        atomic_write(counter, str(number) + '\n')
        if reservation_dir:
            reservation = Path(reservation_dir)
            reservation.mkdir(parents=True, exist_ok=True)
            atomic_write(reservation / 'qa-build-number', str(number) + '\n')
        return number


def stamp_product(path, reservation_dir):
    """Runs after ProcessInfoPlistFile, before signing. Generated plists too."""
    number = int((Path(reservation_dir) / 'qa-build-number').read_text().strip())
    if number < 1:
        raise ValueError('Invalid reserved build number')
    path = Path(path)
    data = plistlib.loads(path.read_bytes())
    data['CFBundleVersion'] = str(number)
    # Built output only, never source. In-place retains permissions and format
    # and avoids touching unrelated generated metadata or any marketing version.
    path.write_bytes(plistlib.dumps(data, fmt=plistlib.FMT_BINARY, sort_keys=False))
    print('QA build ' + str(number) + ': ' + path.parent.name)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--project')
    parser.add_argument('--floor', type=int, default=0)
    parser.add_argument('--reservation-dir')
    parser.add_argument('--configuration', default='Debug')
    parser.add_argument('--stamp-product')
    args = parser.parse_args()
    if args.stamp_product:
        if not args.reservation_dir:
            parser.error('--reservation-dir is required for stamping')
        stamp_product(args.stamp_product, args.reservation_dir)
    elif args.project:
        state = RELEASE_LEDGER if args.configuration == 'Release' else None
        print(reserve(args.project, args.floor, args.reservation_dir, release_state=state))
    else:
        parser.error('--project or --stamp-product is required')


if __name__ == '__main__':
    main()
