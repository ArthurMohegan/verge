"""Build and check a Finder-ready Verge installer without a graphical session."""

from pathlib import Path
import platform
import subprocess
import sys

from dmgbuild import build_dmg
from ds_store import DSStore
from mac_alias import Alias

ASSETS = Path(__file__).resolve().parents[1] / "assets"
BACKGROUND = ASSETS / "dmg/background.png"
ICONS = {"Verge.app": (170, 185), "Applications": (470, 185)}

# `diskutil image ... --plist` (used by dmgbuild 2.x) is only available on
# macOS 14+. Older systems use hdiutil with the legacy dmgbuild 1.x wheels.
LEGACY_DISKUTIL = int((platform.mac_ver()[0] or "0").split(".")[0]) < 14


def verify_layout(volume):
    with DSStore.open(str(volume / ".DS_Store"), "r") as store:
        view = store["."]["icvp"]
        alias = Alias.from_bytes(view["backgroundImageAlias"])
        background = volume / ".background.png"
        if (view["backgroundType"] != 2 or alias.target.filename != background.name
                or alias.target.cnid != background.stat().st_ino
                or background.read_bytes() != BACKGROUND.read_bytes()):
            raise ValueError("Finder background does not point to the packaged artwork")
        if store["."]["bwsp"]["WindowBounds"] != "{{200, 160}, {640, 380}}":
            raise ValueError("Unexpected Finder window bounds")
        if store["."]["icvl"] != (b"type", b"icnv") or view["iconSize"] != 112:
            raise ValueError("Unexpected Finder icon view")
        for name, position in ICONS.items():
            if store[name]["Iloc"] != position:
                raise ValueError(f"Wrong Finder icon position for {name}")
    if (volume / "Applications").readlink() != Path("/Applications"):
        raise ValueError("Invalid Applications drop target")


def build(bundle, image):
    # The 144 DPI background is a 640 x 380 point canvas. Its arrow is at y=185.
    # Do not hide the app extension via FinderInfo. It invalidates strict code signing.
    # UDBZ (bzip2) is slower to create but keeps the installer compact enough
    # for browser-based release uploads on every supported macOS version.
    build_dmg(str(image), "Verge", settings={
        "format": "UDBZ",
        "files": [str(bundle)],
        "symlinks": {"Applications": "/Applications"},
        "background": str(BACKGROUND),
        "icon": str(ASSETS / "icons/icon.icns"),
        "window_rect": ((200, 160), (640, 380)),
        "icon_locations": ICONS,
        "icon_size": 112,
        "text_size": 14,
    })
    subprocess.run(["hdiutil", "verify", image], check=True)
    volume = image.parent / "mounted"
    volume.mkdir()
    if LEGACY_DISKUTIL:
        subprocess.run(["hdiutil", "attach", "-readonly", "-nobrowse",
                        "-mountpoint", volume, image], check=True)
    else:
        subprocess.run(["diskutil", "image", "attach", "--readOnly", "--nobrowse",
                        "--mountPoint", volume, image], check=True)
    try:
        verify_layout(volume)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", volume / "Verge.app"], check=True)
        subprocess.run(["diff", "-qr", bundle, volume / "Verge.app"], check=True)
    finally:
        if LEGACY_DISKUTIL:
            subprocess.run(["hdiutil", "detach", volume], check=True)
        else:
            subprocess.run(["diskutil", "eject", volume], check=True)


if __name__ == "__main__":
    build(Path(sys.argv[1]), Path(sys.argv[2]))
