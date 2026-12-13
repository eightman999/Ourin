"""Exercise the compiled event handlers and verify saves only on a clean shutdown."""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import tempfile


def run(product, root, events, unload=True):
    frames = [f"*L:{root}/"]
    for i, event in enumerate(events):
        frames.extend([f"*S:{i}", "GET SHIORI/3.0", "Sender: Ourin", "Charset: UTF-8", f"ID: {event}"])
        if event == "OnMouseDoubleClick":
            frames += ["Reference0: 220", "Reference1: 150", "Reference2: 0",
                       "Reference3: 0", "Reference4: head", "Reference5: 0"]
        frames.append("")
    if unload:
        frames.append("*U:")
    result = subprocess.run(product, input=("\r\n".join(frames) + "\r\n").encode(),
                            capture_output=True, timeout=10)
    if result.returncode:
        raise RuntimeError(result.stderr.decode(errors="replace")[-256:])
    replies = result.stdout.decode().split("\r\n\r\n")
    assert replies.pop() == "" and len(replies) == len(events)
    for i, reply in enumerate(replies):
        assert reply.startswith(f"*S:{i}\r\nSHIORI/3.0 20") and "ErrorDescription:" not in reply
    return replies


def main(product, dll, arch=None):
    product = ["/usr/bin/arch", "-" + arch, product] if arch else [product]
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve() / "ハイネ" / "ghost/master"
        root.mkdir(parents=True)
        dest = root / "haine.dll"
        dest.write_bytes(bytes(dll.stat().st_size))
        try:
            run(product, root, ["version"])
        except RuntimeError as error:
            assert "incompatible haine.dll" in str(error)
        else:
            raise AssertionError("different DLL accepted")
        assert list(root.iterdir()) == [dest]
        shutil.copyfile(dll, dest)
        # The DLL catches handler panics. A missing optional reference must
        # not take down the child process or lose the next request.
        incomplete, health = run(product, root, ["OnMouseMove", "version"], unload=False)
        assert "204 No Content" in incomplete and "Value: 1.5.3" in health
        assert not (root / "vars.json").exists()
        version, first, boot, menu, close = run(product, root, [
            "version", "OnFirstBoot", "OnBoot", "OnMouseDoubleClick", "OnClose"])
        assert "Value: 1.5.3" in version and "204 No Content" in first
        assert "Marker: 邂逅(1/3)" in boot and r"\s[1000100]" in boot
        script, = [line for line in boot.splitlines() if line.startswith("Value: ")]
        assert script.count(r"\x") == 23 and r"\s[1000100]" in script.rsplit(r"\x", 1)[1]
        assert "\n" not in boot.replace("\r\n", "")
        assert r"\q[" in menu and "OnAiTalk" in menu and r"\-" in close
        save = root / "vars.json"
        previous = save.read_bytes()
        assert json.loads(previous)["total_boot_count"] == 1
        run(product, root, ["OnBoot"], unload=False)
        assert save.read_bytes() == previous
        second, continuation, third, unlocked = run(
            product, root, ["OnBoot", "OnAiTalk", "OnAiTalk", "OnMouseDoubleClick"])
        assert "Marker: 邂逅" not in second and r"\s[1000100]" in second
        assert "Marker: 邂逅(2/3)" in continuation and "Marker: 邂逅(3/3)" in third
        assert "OnCheckTalkCollection" in unlocked and "OnStoryHistoryMenu" in unlocked
        after_restart, = run(product, root, ["OnMouseDoubleClick"], unload=False)
        assert "OnCheckTalkCollection" in after_restart
        assert json.loads(save.read_bytes())["total_boot_count"] == 2
        backup = root / "vars.json.bak"
        assert backup.read_bytes() == previous
        for invalid in (b"{", b'{"total_boot_count":"broken"}', None):
            if invalid is None:
                save.unlink()
            else:
                save.write_bytes(invalid)
            try:
                run(product, root, ["OnBoot"])
            except RuntimeError as error:
                assert "preserved" in str(error)
            else:
                raise AssertionError("invalid save accepted")
            assert backup.read_bytes() == previous
            assert (save.read_bytes() if save.exists() else None) == invalid
        log = root / "haine.log"
        log.unlink()
        log.symlink_to(backup)
        try:
            run(product, root, ["version"])
        except RuntimeError as error:
            assert "unexpected file type" in str(error)
        else:
            raise AssertionError("linked log accepted")
        assert backup.read_bytes() == previous
        print("Haine SHIOLINK: revision guard, boot, menu, close, EOF, save/restore, damaged saves and links passed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("product", type=Path)
    parser.add_argument("dll", type=Path)
    parser.add_argument("--arch", choices=("arm64", "x86_64"))
    args = parser.parse_args()
    main(args.product.resolve(), args.dll.resolve(), args.arch)
