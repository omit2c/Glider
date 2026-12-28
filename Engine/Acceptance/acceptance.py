#!/usr/bin/env python3
"""Checks whole backups from the outside, as docs/acceptance.md describes.

    swift build -c release --product glider-dev
    Acceptance/acceptance.py <days|kill|protect|full|large> --destination <folder> [--strategy <name>] [--files <number>]

Everything goes into a new folder at the destination and a new temporary folder on this Mac. Both are removed
at the end. The script compares files with its own code and never relies on what Glider says about itself.
"""
import argparse, ctypes, hashlib, json, os, random, re, shutil, signal, stat, subprocess, sys, tempfile, time, unicodedata, uuid

TOOL = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../.build/release/glider-dev")
libc = ctypes.CDLL(None, use_errno=True)
LOCKED, HIDDEN, NOFOLLOW = stat.UF_IMMUTABLE, stat.UF_HIDDEN, 1
failures = []


def check(what, ok, detail=""):
    print(("ok      " if ok else "FAILED  ") + what + (f": {detail}" if detail != "" else ""), flush=True)
    if not ok: failures.append(what)


def compare(what, expected, found):
    wrong = [f"missing {p}" for p in expected.keys() - found.keys()] + [f"unexpected {p}" for p in found.keys() - expected.keys()]
    wrong += [f"{p}: {expected[p]} is {found[p]}" for p in expected.keys() & found.keys() if expected[p] != found[p]]
    check(what, not wrong, f"{len(expected)} items" if not wrong else f"{len(wrong)} differences, {sorted(wrong)[:4]}")


def digest(path):
    with open(path, "rb") as file: return hashlib.file_digest(file, "sha256").hexdigest()[:16]


def tag(path):
    buffer = ctypes.create_string_buffer(100)
    size = libc.getxattr(os.fsencode(path), b"org.glider.test", buffer, 100, 0, NOFOLLOW)
    return buffer.raw[:max(size, 0)]


def items(root, metadata=False, excluding=lambda path: False):
    """What is below a folder, by its composed name. SMB lists all names decomposed."""
    found = {}
    for folder, folders, files in os.walk(root):
        for name in folders + files:
            path = os.path.join(folder, name)
            short = os.path.relpath(path, root)
            if name == ".DS_Store" or excluding(short): continue
            info = os.lstat(path)
            if stat.S_ISLNK(info.st_mode): value = ("link", os.readlink(path))
            elif stat.S_ISDIR(info.st_mode): value = ("folder",)
            else: value = ("file", digest(path), info.st_mtime_ns // 1000)
            if metadata:
                value += (info.st_mtime_ns // 1000, round(info.st_birthtime, 3), info.st_flags & (LOCKED | HIDDEN))
                if value[0] != "link": value += (oct(info.st_mode & 0o777),)
                if value[0] == "file": value += (tag(path),)
            found[unicodedata.normalize("NFC", short)] = value
    return found


class Backup:
    def __init__(self, options, strategy, rules=(), exceptions=()):
        self.here = os.path.realpath(tempfile.mkdtemp(prefix="glider-acceptance-"))
        self.there = os.path.join(os.path.realpath(options.destination), "Acceptance " + str(uuid.uuid4())[:8])
        self.source, self.catalogs = self.here + "/source", self.here + "/catalogs"
        self.preset = self.here + "/preset.json"
        os.mkdir(self.source)
        os.mkdir(self.there)
        self.write_preset(strategy, rules, exceptions)

    def write_preset(self, strategy, rules, exceptions):
        folder = lambda path: {"bookmark": "", "lastKnownPath": path}
        preset = dict(
            id=str(uuid.uuid4()).upper(), name="Test", strategy=strategy, cloudMode="localOnly", destination=folder(self.there),
            sources=[dict(id=str(uuid.uuid4()).upper(), folderName="S", folder=folder(self.source))],
            rules=[dict(id=str(n), isEnabled=True, kind=kind) for n, kind in enumerate(rules)], exceptions=list(exceptions),
            retention={}, profileIDs=[], acceptedOmissions=[], concurrency={}, ignoredSuggestions=[],
            suggestions=dict(files=10_000, bytes=5_000_000_000, smallFiles=5_000, smallFileSize=16_384, depth=20, folderNames=[]))
        with open(self.preset, "w") as file: json.dump(dict(format=5, preset=preset), file)

    @property
    def set(self): return self.there + "/Glider Backups/Test"
    @property
    def current(self): return self.set + "/Current/S"

    def command(self, name, *arguments):
        return [TOOL, name, "--preset", self.preset, "--catalogs", self.catalogs, *arguments]

    def do(self, name, *arguments, expect=0):
        result = subprocess.run(self.command(name, *arguments), capture_output=True, text=True)
        if result.returncode != expect:
            check(f"{name} {' '.join(arguments)} ends with {expect}", False, f"{result.returncode} {result.stdout[-600:]} {result.stderr[-300:]}")
        return result.stdout

    def newest(self): return int(self.do("states").split(":")[0])

    def become_another_mac(self):
        """Only the destination is left, and a preset that names nothing but the folder."""
        self.catalogs = self.here + "/catalogs of another Mac"
        with open(self.preset) as file: document = json.load(file)
        for key in ["backupSetID", "destinationVolume", "destinationSubfolder"]: document["preset"].pop(key, None)
        with open(self.preset, "w") as file: json.dump(document, file)

    def clean(self):
        for folder in [self.here, self.there]:
            subprocess.run(["chflags", "-R", "nouchg", folder], capture_output=True)
            shutil.rmtree(folder)


def numbers(output, label):
    """Files and folders of a line such as `new: 3 files, 1 folders, 10 bytes`."""
    match = re.search(rf"(?:^|, |these ){label}: (\d+) files, (\d+) folders", output, re.M)
    return tuple(map(int, match.groups()))


# Three days with every kind of change

def write(root, name, text, created=None, modified=None):
    path = os.path.join(root, name)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as file: file.write(text if isinstance(text, bytes) else text.encode())
    if modified: os.utime(path, (modified, modified))
    if created: subprocess.run(["/usr/bin/xcrun", "SetFile", "-d", time.strftime("%m/%d/%Y %H:%M:%S", time.localtime(created)), path], check=True)
    return path


def first_day(root):
    for name, text in {
        "A": "A1", "B": "B", "sneaky": "before", "folder/one/two/three/deep": "deep", "folder/case": "case", "switch": "a file",
        "Re\u0301sume\u0301 (NFD)": "decomposed", "Résumé (NFC)": "composed", 'odd: ? * < > | " name': "odd", "empty": "",
        "Note.rtfd/TXT.rtf": "text", "Note.rtfd/image.png": "image", "node_modules/left out/x.js": "x", "node_modules/keep/this": "kept",
        "big": random.randbytes(5_000_000),
    }.items(): write(root, name, text)
    os.makedirs(root + "/empty folder")
    os.symlink("A", root + "/link")
    os.symlink("/nowhere/at all", root + "/broken link")
    write(root, "old", "old", created=1_000_000_000, modified=1_200_000_000)
    write(root, "created later", "copied", created=1_300_000_000, modified=1_200_000_000)
    tagged = write(root, "tagged", "tagged")
    assert libc.setxattr(os.fsencode(tagged), b"org.glider.test", b"value", 5, 0, 0) == 0
    os.chmod(write(root, "tool", "#!/bin/sh"), 0o750)
    os.chflags(write(root, "hidden", "hidden"), HIDDEN)
    os.chflags(write(root, "locked", "locked"), LOCKED)


def second_day(root):
    write(root, "A", "A 2")
    write(root, "C", "C")
    os.remove(root + "/B")
    os.rename(root + "/folder/case", root + "/folder/between")
    os.rename(root + "/folder/between", root + "/folder/Case")
    os.remove(root + "/switch")
    write(root, "switch/inside", "now a folder")
    write(root, "Note.rtfd/TXT.rtf", "changed text")


def third_day(root):
    write(root, "B", "another B")
    os.remove(root + "/C")
    shutil.rmtree(root + "/switch")
    write(root, "switch", "a file again")
    # The same size and time, so only the content tells.
    time_before = os.stat(root + "/sneaky").st_mtime
    write(root, "sneaky", "after!", modified=time_before)
    shutil.rmtree(root + "/folder/one")


def is_excluded(path): return path.startswith("node_modules/") and path != "node_modules/keep" and not path.startswith("node_modules/keep/")


def days(options):
    strategy = options.strategy
    backup = Backup(options, strategy, [dict(type="folderName", value="node_modules")], ["S/node_modules/keep"])
    try:
        states, gone = {}, {}
        for number, change in enumerate([first_day, second_day, third_day], 1):
            before = items(backup.source, excluding=is_excluded)
            change(backup.source)
            now = items(backup.source, excluding=is_excluded)
            gone.update({path: before[path] for path in before.keys() - now.keys()})
            preview = backup.do("run", "--dry-run")
            output = backup.do("run")
            planned = [numbers(preview, label)[0] for label in ["new", "changed"]]
            compared, copied = numbers(preview, "to compare")[0], numbers(output, "copied")[0]
            hidden = 1 if number == 3 else 0
            check(f"day {number}: the preview matches the run", copied == sum(planned) + hidden and compared >= hidden,
                  f"{planned[0]} new, {planned[1]} changed, {compared} to compare, {copied} copied")
            found = items(backup.current)
            if strategy == "incremental":
                kept = {path: gone[path] for path in gone.keys() - now.keys() if path in found}
                lost = [p for p in gone.keys() - now.keys() - found.keys() if not any(q == p or q.startswith(p + "/") for q in now) and gone[p][0] != "folder"]
                # A change of kind or letter case cannot keep both at one place, so the old item goes to `Deleted`.
                allowed = {"folder/case", "switch", "switch/inside"}
                check(f"day {number}: deleted files stay", set(lost) <= allowed, f"{len(kept)} kept, moved aside: {sorted(lost)}")
                found = {path: value for path, value in found.items() if path not in kept}
            compare(f"day {number}: the copies equal the originals", now, found)
            again = backup.do("run")
            check(f"day {number}: a second run copies nothing", numbers(again, "copied") == (0, 0))
            states[number] = (backup.newest(), items(backup.source, metadata=True, excluding=is_excluded))
        aside = items(backup.set + "/Deleted") if os.path.isdir(backup.set + "/Deleted") else {}
        if strategy == "mirror":
            check("deleted files are in the folder Deleted", {p.split("/", 2)[2] for p, v in aside.items() if v[0] == "file"} >= {"B", "C"})

        backup.become_another_mac()
        backup.do("import")
        if strategy != "versioned": states = {3: states[3]}
        for number, (run, expected) in states.items():
            target = f"{backup.here}/day {number}"
            backup.do("restore", "--run", str(run), "--to", target)
            compare(f"day {number} comes back on another Mac, with dates, flags, permissions and attributes", expected, items(target + "/S", metadata=True))
        if strategy == "versioned":
            version = backup.do("versions", "S/B").splitlines()[-1].split()[1].strip(":")
            backup.do("restore", "--version", version, "--to", backup.here + "/one")
            with open(backup.here + "/one/B") as file: check("a deleted version of one file comes back", file.read() == "B")

        backup.do("verify")
        check("the integrity check finds nothing wrong", True)
        damaged, missing = backup.current + "/big", backup.current + "/tagged"
        info = os.stat(damaged)
        with open(damaged, "r+b") as file:
            file.seek(2_500_000)
            byte = file.read(1)[0]
            file.seek(2_500_000)
            file.write(bytes([byte ^ 1]))
        os.utime(damaged, ns=(info.st_mtime_ns, info.st_mtime_ns))
        os.remove(missing)
        lines = [line for line in backup.do("verify", expect=2).splitlines() if "(version" in line]
        check("it finds one changed bit and a missing file, and nothing else", len(lines) == 2 and any("S/big" in l and "damaged" in l for l in lines)
              and any("S/tagged" in l and "missing" in l for l in lines), lines)
    finally: backup.clean()


# kill -9 at any time

def kill(options):
    strategy, count = options.strategy, options.files or 200
    backup = Backup(options, strategy)
    chance = random.Random(7)
    try:
        for index in range(count): write(backup.source, f"folder {index % 12}/{index}", f"old {index} " + "x" * chance.randrange(20_000))
        write(backup.source, "large", random.randbytes(20_000_000))
        started = time.monotonic()
        backup.do("run")
        duration = time.monotonic() - started
        old, first = items(backup.source), (backup.newest(), items(backup.source, metadata=True))
        for index in range(0, count, 2): write(backup.source, f"folder {index % 12}/{index}", f"new {index} " + "y" * chance.randrange(20_000))
        for index in range(1, count, 10): os.remove(backup.source + f"/folder {index % 12}/{index}")
        for index in range(count // 5): write(backup.source, f"added {index % 3}/{index}", f"added {index}")
        write(backup.source, "large", random.randbytes(21_000_000))
        new = items(backup.source)
        changed = [path for path, value in new.items() if path in old and old[path] != value]
        kills, progress = 0, []

        def modified(path):
            try: return os.lstat(backup.current + "/" + path).st_mtime_ns // 1000
            except FileNotFoundError: return 0   # archived, and not replaced yet

        for attempt in range(options.kills):
            waiting = [path for path in changed if modified(path) == old[path][2]]
            watched = chance.choice(waiting) if waiting else None
            process = subprocess.Popen(backup.command("run", "--confirm", "S=1000000"), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            # In turn: as soon as this Mac claims the backup, when one random file is replaced, and at any time.
            moment = attempt % 3
            while process.poll() is None:
                if moment == 0 and any(name.startswith("writer.") for name in os.listdir(backup.set + "/.glider")): break
                if moment == 1 and (not waiting or modified(watched) != old[watched][2]): break
                if moment == 2: break
            try: process.wait(timeout=duration * chance.uniform(0, 1) if moment == 2 else 0)
            except subprocess.TimeoutExpired:
                process.send_signal(signal.SIGKILL)
                process.wait()
                kills += 1
            found = items(backup.current)
            files = {p: v for p, v in found.items() if v[0] == "file"}
            broken = [p for p, v in files.items() if v not in (old.get(p), new.get(p))]
            lost = [p for p, v in new.items() if v[0] == "file" and p in old and p not in files]
            if strategy == "versioned" and lost:
                archived = {p.split("/", 2)[2]: v for p, v in items(backup.set + "/Versions").items() if p.count("/") > 1}
                lost = [p for p in lost if archived.get(p) != old[p]]
            replaced = sum(1 for p, v in files.items() if p in old and old[p] != new.get(p) and v == new.get(p))
            progress.append(replaced)
            check(f"kill {attempt + 1}: every file is whole, the old or the new one", not broken and not lost, f"{replaced} replaced so far {broken[:3]} {lost[:3]}")
        check("runs were killed between two replacements", any(0 < number < len(changed) for number in progress), f"{kills} kills, {progress} of {len(changed)} replaced")
        output = backup.do("run", "--confirm", "S=1000000")
        print("        " + (re.search("recovered run .*", output) or ["nothing to recover"])[0])
        # Incremental keeps what was deleted.
        finished = old | new if strategy == "incremental" else new
        compare("the next run finishes the backup", finished, items(backup.current))
        check("nothing is left in the staging area", not os.listdir(backup.set + "/.glider/staging") and not os.listdir(backup.set + "/.glider/journal"))
        backup.do("verify")
        if strategy == "versioned":
            backup.become_another_mac()
            backup.do("import")
            backup.do("restore", "--run", str(first[0]), "--to", backup.here + "/first")
            compare("the state before the kills comes back on another Mac", first[1], items(backup.here + "/first/S", metadata=True))
    finally: backup.clean()


# Protection rules

def protect(options):
    backup = Backup(options, options.strategy)
    try:
        for index in range(40): write(backup.source, f"folder/{index}", f"text {index}")
        backup.do("run")
        full = items(backup.current)
        for index in range(30): os.remove(f"{backup.source}/folder/{index}")
        write(backup.source, "new", "new")
        output = subprocess.run(backup.command("run"), capture_output=True, text=True).stdout
        found = items(backup.current)
        if options.strategy == "incremental": check("30 of 40 deletions change nothing", full.items() <= found.items())
        else: check("30 of 40 deletions wait for a confirmation", "waiting for confirmation" in output and full.items() <= found.items())
        check("a new file is backed up meanwhile", "new" in found)
        if options.strategy != "incremental":
            backup.do("run", "--confirm", "S=30")
            compare("after the confirmation they are carried out", items(backup.source), items(backup.current))

        shutil.rmtree(backup.source)
        os.mkdir(backup.source)
        full = items(backup.current)
        output = subprocess.run(backup.command("run"), capture_output=True, text=True).stdout
        compare("an empty source deletes nothing", full, items(backup.current))
        os.rmdir(backup.source)
        subprocess.run(backup.command("run"), capture_output=True)
        compare("a missing source deletes nothing", full, items(backup.current))

        os.mkdir(backup.source)
        write(backup.source, "file", "text")
        with open(backup.preset) as file: document = json.load(file)
        right = json.dumps(document["preset"]["destinationVolume"])
        document["preset"]["destinationVolume"] = {
            key: "00000000-0000-0000-0000-000000000000" if isinstance(value, str) and re.fullmatch("[0-9A-F-]{36}", value) else
            "other-" + value if isinstance(value, str) else {k: "other-" + v if isinstance(v, str) else v for k, v in value.items()} if isinstance(value, dict) else value
            for key, value in document["preset"]["destinationVolume"].items()}
        assert json.dumps(document["preset"]["destinationVolume"]) != right
        with open(backup.preset, "w") as file: json.dump(document, file)
        output = backup.do("run", expect=1)
        check("another volume at the same path is refused", "wrongVolume" in output, output.strip().splitlines()[-2:])
        compare("and nothing is written there", full, items(backup.current))
    finally: backup.clean()


# A destination that fills up

def full(options):
    image = tempfile.mkdtemp(prefix="glider-acceptance-image-")
    volume = image + "/volume"
    subprocess.run(["hdiutil", "create", "-quiet", "-size", "400m", "-fs", "APFS", "-volname", "Full", image + "/full.dmg"], check=True)
    subprocess.run(["hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", volume, image + "/full.dmg"], check=True)
    options.destination = volume
    backup = Backup(options, "versioned")
    try:
        for index in range(100): write(backup.source, f"{index}", random.randbytes(100_000))
        backup.do("run")
        state = (backup.newest(), items(backup.source, metadata=True))
        for index in range(100, 6100): write(backup.source, f"{index}", random.randbytes(30_000))
        # Something else takes the space during the run, after Glider has checked it.
        process = subprocess.Popen(backup.command("run"), stdout=subprocess.PIPE, text=True)
        while len(os.listdir(backup.current)) < 110 and process.poll() is None: time.sleep(0.002)
        try:
            with open(volume + "/filler", "wb", buffering=0) as filler:
                while filler.write(b"x" * 1_000_000): pass
        except OSError as error: print("        the volume is full:", error.strerror)
        output = process.communicate()[0]
        check("the run fails because the destination is full", process.returncode == 1 and "full" in output, output.strip().splitlines()[-2:])
        found, source = items(backup.current), items(backup.source)
        check("every copy is whole", found.items() <= source.items(), f"{len(found)} of {len(source)}")
        compare("the state before is untouched", state[1], {p: v for p, v in items(backup.source, metadata=True).items() if p in state[1]})
        os.remove(volume + "/filler")
        backup.do("run")
        compare("the next run finishes the backup", source, items(backup.current))
        backup.do("restore", "--run", str(state[0]), "--to", backup.here + "/first")
        compare("the state before comes back", state[1], items(backup.here + "/first/S", metadata=True))
    finally:
        backup.clean()
        subprocess.run(["hdiutil", "detach", "-quiet", "-force", volume], check=True)
        shutil.rmtree(image)


# Many small files

def large(options):
    count = options.files or 100_000
    backup = Backup(options, "versioned", [dict(type="folderName", value="left out")])
    chance = random.Random(3)
    block = chance.randbytes(4_000_000)

    def timed(what, *command):
        started = time.monotonic()
        output = backup.do(*command)
        print(f"        {what}: {time.monotonic() - started:.1f} s", flush=True)
        return output

    try:
        for folder in range(count // 25):
            # Up to 12 levels deep, and every fifth folder is excluded.
            path = f"{backup.source}/{'left out' if folder % 5 == 4 else 'project'} {folder % 50 if folder % 5 != 4 else ''}".rstrip() + f"/{folder // 250}"
            path += "".join(f"/level {level}" for level in range(folder % 10)) + f"/{folder}"
            os.makedirs(path)
            for index in range(25):
                start, size = chance.randrange(3_900_000), chance.randrange(4_000, 32_000)
                with open(f"{path}/file {index}", "wb") as file: file.write(block[start:start + size])
        for index in range(3): write(backup.source, f"large {index}", random.randbytes(300_000_000))
        expected = items(backup.source, metadata=True, excluding=lambda path: path.startswith("left out"))
        files = sum(1 for value in expected.values() if value[0] == "file")
        print(f"        {count + 3} files, {files} of them without the exclusion")
        preview = timed("preview", "run", "--dry-run")
        output = timed("first run", "run")
        check("the preview matches the run", numbers(preview, "new") == numbers(output, "copied") and numbers(output, "copied")[0] == files, numbers(output, "copied"))
        check("a second run copies nothing", numbers(timed("second run", "run"), "copied") == (0, 0))
        compare("the copies equal the originals", {p: v[:1] if v[0] == "folder" else v[:3] for p, v in expected.items()}, items(backup.current))
        timed("integrity check", "verify")
        timed("restore", "restore", "--run", str(backup.newest()), "--to", backup.here + "/restored")
        compare("everything comes back", expected, items(backup.here + "/restored/S", metadata=True))
    finally: backup.clean()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("scenario", choices=["days", "kill", "protect", "full", "large"])
    parser.add_argument("--destination", required=True)
    parser.add_argument("--strategy", default="versioned", choices=["mirror", "incremental", "versioned"])
    parser.add_argument("--files", type=int)
    parser.add_argument("--kills", type=int, default=9)
    options = parser.parse_args()
    print(options.scenario, options.strategy, flush=True)
    globals()[options.scenario](options)
    print(f"{len(failures)} failed" if failures else "all passed")
    sys.exit(1 if failures else 0)
