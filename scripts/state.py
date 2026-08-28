#!/usr/bin/python3
"""Bounded, descriptor-safe access to the plugin's own files: settings.json,
state.json, pool.json, ui.json, the API-key fallback and the cache directory.

    state.py mkdir <dir>                   make <dir> exist, ours and 0700
    state.py read  <file> <max-bytes>      print the file; exit 4 when absent
    state.py write <file> <max-bytes>      replace the file with stdin

Every check is made on the descriptor that is then used, never on the path a
second time, so nothing can be swapped in between the check and the use:

- the parent directory is opened with O_NOFOLLOW|O_DIRECTORY and must be a
  directory owned by this user with no group/other permission bits (nobody
  else can plant an entry in it);
- the file is opened relative to that directory descriptor with O_NOFOLLOW
  (a symlink is refused, not followed) and O_NONBLOCK (a FIFO cannot hang
  the open), and must be a regular file owned by this user no larger than
  <max-bytes>; the read itself stops at <max-bytes>+1, so a file that grows
  after fstat is still refused rather than truncated;
- a write goes to a fresh O_EXCL 0600 temp file created through that same
  directory descriptor, is fsynced, and is renamed over the destination
  name. The destination is never opened, so a symlink planted there is
  replaced, never written through. The payload is capped before anything
  is created.

Exit codes: 0 ok, 1 refused or failed, 2 usage, 4 no such file (read only).

/usr/bin/python3 is named directly: python3 is part of omarchy-base (uwsm,
ufw, python-gobject), and `env python3` could resolve to a version manager's
shim instead.
"""
import errno
import os
import stat
import sys

UID = os.getuid()
DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
READ_FLAGS = os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NOCTTY | os.O_NONBLOCK
CREATE_FLAGS = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC
CHUNK = 1 << 16


def die(message, code=1):
    sys.stderr.write("state.py: %s\n" % message)
    sys.exit(code)


def describe(path, error):
    # O_NOFOLLOW on a symlink is ELOOP; with O_DIRECTORY Linux says ENOTDIR.
    # The refusal was already made on the open; lstat only picks the wording.
    if error.errno in (errno.ELOOP, errno.ENOTDIR) and os.path.islink(path):
        return "%s is a symbolic link" % path
    return "%s: %s" % (path, error.strerror)


def split(path):
    directory, name = os.path.split(os.path.abspath(path))
    if name in ("", ".", ".."):
        die("bad file name %r" % path, 2)
    return directory, name


def open_dir(path, tighten=False):
    """The directory, verified on its descriptor: ours and private."""
    try:
        fd = os.open(path, DIR_FLAGS)
    except OSError as e:
        die(describe(path, e))
    st = os.fstat(fd)
    if st.st_uid != UID:
        die("%s is not owned by this user" % path)
    if stat.S_IMODE(st.st_mode) & 0o077:
        if not tighten:
            die("%s is accessible to other users (mode %04o)" % (path, stat.S_IMODE(st.st_mode)))
        os.fchmod(fd, 0o700)
    return fd


def read_bounded(fd, limit):
    """At most limit+1 bytes from fd: one over means 'too big', not 'cut'."""
    chunks, size = [], 0
    while size <= limit:
        chunk = os.read(fd, min(CHUNK, limit + 1 - size))
        if not chunk:
            break
        chunks.append(chunk)
        size += len(chunk)
    return b"".join(chunks)


def cmd_mkdir(path):
    os.makedirs(path, 0o700, exist_ok=True)
    os.close(open_dir(path, tighten=True))


def cmd_read(path, limit):
    directory, name = split(path)
    dfd = open_dir(directory)
    try:
        fd = os.open(name, READ_FLAGS, dir_fd=dfd)
    except FileNotFoundError:
        sys.exit(4)
    except OSError as e:
        die(describe(path, e))
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode):
        die("%s is not a regular file" % path)
    if st.st_uid != UID:
        die("%s is not owned by this user" % path)
    if st.st_size > limit:
        die("%s is larger than %d bytes" % (path, limit))
    data = read_bounded(fd, limit)
    if len(data) > limit:
        die("%s grew past %d bytes while being read" % (path, limit))
    sys.stdout.buffer.write(data)
    sys.stdout.buffer.flush()


def cmd_write(path, limit):
    data = sys.stdin.buffer.read(limit + 1)
    if len(data) > limit:
        die("payload for %s is larger than %d bytes" % (path, limit))
    directory, name = split(path)
    dfd = open_dir(directory)
    temp = ".%s.%d.tmp" % (name, os.getpid())
    try:
        fd = os.open(temp, CREATE_FLAGS, 0o600, dir_fd=dfd)
    except OSError as e:
        die(describe(os.path.join(directory, temp), e))
    try:
        with os.fdopen(fd, "wb") as out:
            out.write(data)
            out.flush()
            os.fsync(out.fileno())
        os.rename(temp, name, src_dir_fd=dfd, dst_dir_fd=dfd)
    except BaseException:
        try:
            os.unlink(temp, dir_fd=dfd)
        except OSError:
            pass
        raise
    os.fsync(dfd)


def limit_arg(value):
    try:
        limit = int(value)
    except ValueError:
        limit = -1
    if limit < 0:
        die("max-bytes must be a non-negative integer", 2)
    return limit


def main(argv):
    os.umask(0o077)
    try:
        if len(argv) == 3 and argv[1] == "mkdir":
            cmd_mkdir(argv[2])
        elif len(argv) == 4 and argv[1] == "read":
            cmd_read(argv[2], limit_arg(argv[3]))
        elif len(argv) == 4 and argv[1] == "write":
            cmd_write(argv[2], limit_arg(argv[3]))
        else:
            die("usage: state.py mkdir <dir> | read <file> <max-bytes> | write <file> <max-bytes>", 2)
    except OSError as e:
        die(str(e))


if __name__ == "__main__":
    main(sys.argv)
