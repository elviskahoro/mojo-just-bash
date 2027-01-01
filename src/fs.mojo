"""In-memory virtual filesystem.

Mirrors upstream `InMemoryFs`: files are a path->content map, directories a
set of absolute paths. All paths stored normalized absolute (see
`normalize_path`). Slice 1 ships only this backend; overlay/read-write/
mountable backends from upstream are on the parity roadmap.
"""

from .util import StrMap, slice_str, sort_strings, starts_with


def normalize_path(cwd: String, path: String) -> String:
    """Resolve `path` against `cwd` into a normalized absolute path."""
    var joined = path
    if not starts_with(path, "/"):
        if cwd == "/":
            joined = "/" + path
        else:
            joined = cwd + "/" + path
    var parts = List[String]()
    var b = joined.as_bytes()
    var i = 0
    while i < len(b):
        while i < len(b) and b[i] == 47:
            i += 1
        if i >= len(b):
            break
        var start = i
        while i < len(b) and b[i] != 47:
            i += 1
        var seg = slice_str(joined, start, i)
        if seg == "." or seg.byte_length() == 0:
            continue
        if seg == "..":
            if len(parts) > 0:
                var kept = List[String]()
                for k in range(len(parts) - 1):
                    kept.append(parts[k])
                parts = kept^
            continue
        parts.append(seg)
    if len(parts) == 0:
        return "/"
    var out = String()
    for k in range(len(parts)):
        out += "/"
        out += parts[k]
    return out^


def parent_path(path: String) -> String:
    var b = path.as_bytes()
    var i = len(b) - 1
    while i > 0 and b[i] != 47:
        i -= 1
    if i <= 0:
        return "/"
    return slice_str(path, 0, i)


def base_name(path: String) -> String:
    var b = path.as_bytes()
    var i = len(b) - 1
    while i >= 0 and b[i] != 47:
        i -= 1
    return slice_str(path, i + 1, len(b))


struct InMemoryFs(Copyable, Movable):
    var files: StrMap
    var dirs: List[String]

    def __init__(out self):
        self.files = StrMap()
        self.dirs = List[String]()
        self.dirs.append("/")

    def has_dir(self, path: String) -> Bool:
        for i in range(len(self.dirs)):
            if self.dirs[i] == path:
                return True
        return False

    def is_file(self, path: String) -> Bool:
        return self.files.has(path)

    def exists(self, path: String) -> Bool:
        return self.files.has(path) or self.has_dir(path)

    def read_file(self, path: String) -> String:
        return self.files.get(path)

    def write_file(mut self, path: String, content: String) -> Bool:
        # Auto-create parent dirs (just-bash/OpenFS behavior: writes never
        # fail just because a parent segment does not exist yet).
        if self.has_dir(path):
            return False
        if not self.make_dir(parent_path(path), True):
            return False
        self.files.set(path, content)
        return True

    def append_file(mut self, path: String, content: String) -> Bool:
        if self.has_dir(path):
            return False
        if not self.make_dir(parent_path(path), True):
            return False
        self.files.set(path, self.files.get(path) + content)
        return True

    def make_dir(mut self, path: String, parents: Bool) -> Bool:
        if self.has_dir(path):
            return parents
        if self.files.has(path):
            return False
        if parents:
            var cur = String()
            var segs = List[String]()
            var b = path.as_bytes()
            var i = 0
            while i < len(b):
                while i < len(b) and b[i] == 47:
                    i += 1
                if i >= len(b):
                    break
                var start = i
                while i < len(b) and b[i] != 47:
                    i += 1
                segs.append(slice_str(path, start, i))
            for k in range(len(segs)):
                cur += "/" + segs[k]
                if self.files.has(cur):
                    return False
                if not self.has_dir(cur):
                    self.dirs.append(cur)
            return True
        if not self.has_dir(parent_path(path)):
            return False
        self.dirs.append(path)
        return True

    def remove_dir(mut self, path: String) -> Bool:
        if path == "/" or not self.has_dir(path):
            return False
        if len(self.list_dir(path)) > 0:
            return False
        var kept = List[String]()
        for i in range(len(self.dirs)):
            if self.dirs[i] != path:
                kept.append(self.dirs[i])
        self.dirs = kept^
        return True

    def remove_file(mut self, path: String) -> Bool:
        if not self.files.has(path):
            return False
        self.files.remove(path)
        return True

    def list_dir(self, path: String) -> List[String]:
        """Sorted child names (files and dirs) directly under `path`."""
        var out = List[String]()
        var prefix = "/" if path == "/" else path + "/"
        for i in range(len(self.dirs)):
            var d = self.dirs[i]
            if d != path and starts_with(d, prefix):
                var rest = slice_str(d, prefix.byte_length(), d.byte_length())
                if not contains_slash(rest):
                    out.append(rest)
        for i in range(self.files.size()):
            var f = self.files.keys[i]
            if starts_with(f, prefix):
                var rest = slice_str(f, prefix.byte_length(), f.byte_length())
                if not contains_slash(rest):
                    out.append(rest)
        sort_strings(out)
        return out^

    def paths_under(self, path: String) -> List[String]:
        """All file+dir paths at or under `path`, sorted (for rm -r, du)."""
        var out = List[String]()
        var prefix = path + "/"
        for i in range(len(self.dirs)):
            if self.dirs[i] == path or starts_with(self.dirs[i], prefix):
                out.append(self.dirs[i])
        for i in range(self.files.size()):
            var f = self.files.keys[i]
            if f == path or starts_with(f, prefix):
                out.append(f)
        sort_strings(out)
        return out^

    def remove_tree(mut self, path: String):
        var all = self.paths_under(path)
        var i = len(all) - 1
        while i >= 0:
            var p = all[i]
            if self.has_dir(p) and p != "/":
                self.remove_dir(p)
            else:
                self.remove_file(p)
            i -= 1

    def copy_tree(mut self, src: String, dst: String) -> Bool:
        if self.is_file(src):
            return self.write_file(dst, self.files.get(src))
        if not self.has_dir(src):
            return False
        if not self.make_dir(dst, True):
            return False
        var names = self.list_dir(src)
        for i in range(len(names)):
            var child_src = src + "/" + names[i] if src != "/" else "/" + names[i]
            var child_dst = dst + "/" + names[i] if dst != "/" else "/" + names[i]
            _ = self.copy_tree(child_src, child_dst)
        return True

    def move_tree(mut self, src: String, dst: String) -> Bool:
        if self.is_file(src):
            var content = self.files.get(src)
            if not self.write_file(dst, content):
                return False
            self.remove_file(src)
            return True
        if not self.has_dir(src):
            return False
        if not self.copy_tree(src, dst):
            return False
        self.remove_tree(src)
        return True


def contains_slash(s: String) -> Bool:
    var b = s.as_bytes()
    for i in range(len(b)):
        if b[i] == 47:
            return True
    return False
