"""MountableFs: one namespace routed by mount point (longest prefix wins).

Design follows upstream just-bash `MountableFs` and the OpenFS model
(jeffchuber/open-fs, jeffchuber/just-bash-openfs): a base filesystem plus
mounts, each mount today an independent in-memory backend, later rows for
read-only local / overlay / remote backends. Every command talks only to
this interface, so `cp` across mounts and backend quirks (e.g. a future
read-only mount rejecting writes) surface naturally.

Routing is at a path-boundary: mount `/data` matches `/data` and
`/data/...` but not `/database`.
"""

from .fs import InMemoryFs, base_name, normalize_path, parent_path
from .util import slice_str, sort_strings, starts_with


struct MountableFs(Copyable, Movable):
    var base: InMemoryFs
    var mount_points: List[String]
    var mount_fss: List[InMemoryFs]

    def __init__(out self):
        self.base = InMemoryFs()
        self.mount_points = List[String]()
        self.mount_fss = List[InMemoryFs]()

    def mount_memory(mut self, mount_point: String):
        """Mount a fresh empty in-memory backend at `mount_point` (absolute)."""
        var mp = normalize_path("/", mount_point)
        var i = 0
        while i < len(self.mount_points):
            if self.mount_points[i] == mp:
                # Re-mounting replaces the backend wholesale.
                self.mount_fss[i] = InMemoryFs()
                return
            i += 1
        _ = self.base.make_dir(parent_path(mp), True)
        self.mount_points.append(mp)
        self.mount_fss.append(InMemoryFs())

    def route(self, path: String) -> Tuple[Int, String]:
        """(mount index or -1 for base, path inside the target backend)."""
        var best = -1
        var best_len = -1
        for i in range(len(self.mount_points)):
            var mp = self.mount_points[i]
            if path == mp or starts_with(path, mp + "/"):
                if mp.byte_length() > best_len:
                    best = i
                    best_len = mp.byte_length()
        if best < 0:
            return (-1, path)
        var mp = self.mount_points[best]
        var inner = slice_str(path, mp.byte_length(), path.byte_length())
        if inner.byte_length() == 0:
            inner = "/"
        return (best, inner)

    def _prefix(self, idx: Int) -> String:
        if idx < 0:
            return String()
        return self.mount_points[idx]

    def has_dir(self, path: String) -> Bool:
        var r = self.route(path)
        if r[0] < 0:
            return self.base.has_dir(path)
        return self.mount_fss[r[0]].has_dir(r[1])

    def is_file(self, path: String) -> Bool:
        var r = self.route(path)
        if r[0] < 0:
            return self.base.is_file(path)
        return self.mount_fss[r[0]].is_file(r[1])

    def exists(self, path: String) -> Bool:
        return self.is_file(path) or self.has_dir(path)

    def read_file(self, path: String) -> String:
        var r = self.route(path)
        if r[0] < 0:
            return self.base.read_file(path)
        return self.mount_fss[r[0]].read_file(r[1])

    def write_file(mut self, path: String, content: String) -> Bool:
        var r = self.route(path)
        if r[0] < 0:
            return self.base.write_file(path, content)
        var inner = self.mount_fss[r[0]]
        var done = inner.write_file(r[1], content)
        self.mount_fss[r[0]] = inner^
        return done

    def append_file(mut self, path: String, content: String) -> Bool:
        var r = self.route(path)
        if r[0] < 0:
            return self.base.append_file(path, content)
        var inner = self.mount_fss[r[0]]
        var done = inner.append_file(r[1], content)
        self.mount_fss[r[0]] = inner^
        return done

    def make_dir(mut self, path: String, parents: Bool) -> Bool:
        var r = self.route(path)
        if r[0] < 0:
            return self.base.make_dir(path, parents)
        var inner = self.mount_fss[r[0]]
        var done = inner.make_dir(r[1], parents)
        self.mount_fss[r[0]] = inner^
        return done
